package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func uid(c string) string { return strings.Repeat("v", 22) + "~" + strings.Repeat(c, 22) }

var rootUID, folderUID, fileUID, outsideUID, stuckUID = uid("r"), uid("d"), uid("f"), uid("o"), uid("s")

func nodeJSON(id, parent, name, kind string) string {
	s := fmt.Sprintf(`{"uid":%q,"parentUid":%q,"name":{"ok":true,"value":%q},"type":%q,"modificationTime":"2026-12-01T10:00:00.000Z"`, id, parent, name, kind)
	if kind == "file" {
		s += `,"activeRevision":{"uid":"rev","storageSize":40,"claimedSize":11}`
	}
	return s + "}"
}

// TestMain doubles as a stand-in for the Proton CLI when FAKE_CLI is set.
func TestMain(m *testing.M) {
	if os.Getenv("FAKE_CLI") == "" {
		os.Setenv("FAKE_CLI", "1")
		os.Exit(m.Run())
	}
	log := os.Getenv("FAKE_LOG")
	lock := log + ".running"
	if err := os.Mkdir(lock, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "two CLI processes ran at once")
		os.Exit(1)
	}
	code := fakeCLI(log)
	os.Remove(lock)
	os.Exit(code)
}

func fakeCLI(log string) int {
	f, _ := os.OpenFile(log, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	fmt.Fprintln(f, strings.Join(os.Args[1:], "|"))
	f.Close()
	time.Sleep(5 * time.Millisecond)
	if _, err := os.Stat(log + ".signedout"); err == nil {
		fmt.Fprintln(os.Stderr, "You need to login first")
		return 1
	}
	command, args := os.Args[2], os.Args[3:]
	for i, a := range args {
		if a == "--" {
			args = args[i+1:]
			break
		}
	}
	id := strings.TrimPrefix(args[0], "/my-files/")
	switch command {
	case "info":
		switch id {
		case "/my-files", rootUID:
			fmt.Println(nodeJSON(rootUID, "", "root", "folder"))
		case folderUID:
			fmt.Println(nodeJSON(folderUID, rootUID, "Docs", "folder"))
		case fileUID, stuckUID:
			fmt.Println(nodeJSON(id, folderUID, "a.txt", "file"))
		case outsideUID:
			fmt.Println(nodeJSON(outsideUID, "", "Other", "folder"))
		default:
			fmt.Fprintln(os.Stderr, "Node not found: x")
			return 1
		}
	case "list":
		fmt.Printf("[\n%s,\n%s\n]\n", nodeJSON(folderUID, rootUID, "Docs", "folder"), nodeJSON(fileUID, rootUID, "a.txt", "file"))
	case "create-folder":
		fmt.Println(nodeJSON(uid("n"), id, args[1], "folder"))
	case "rename":
		fmt.Println(nodeJSON(id, rootUID, args[1], "file"))
	case "trash", "move":
		fmt.Printf("[\n{\"uid\":%q,\"ok\":%v}\n]\n", id, id != stuckUID)
	case "upload":
		found, _ := filepath.Glob(args[0])
		if len(found) != 1 {
			fmt.Println(`{"transferredItems":0,"skippedItems":0,"failures":[{"error":"no local file"}]}`)
			return 1
		}
		data, _ := os.ReadFile(found[0])
		os.WriteFile(log+".uploaded", append([]byte(filepath.Base(found[0])+"\n"), data...), 0o600)
		fmt.Println(`{"transferredItems":1,"skippedItems":0,"failures":[]}`)
	case "download":
		os.WriteFile(filepath.Join(args[1], "a.txt"), []byte("hello world"), 0o600)
		fmt.Println(`{"transferredItems":1,"skippedItems":0,"failures":[]}`)
	}
	return 0
}

type rig struct {
	t      *testing.T
	server *Server
	web    *httptest.Server
	log    string
	key    string
}

func newRig(t *testing.T) *rig {
	dir := t.TempDir()
	t.Setenv("FAKE_LOG", filepath.Join(dir, "log"))
	store := Store{filepath.Join(dir, "state")}
	s, err := newServer(newProton(os.Args[0], "/my-files"), store, filepath.Join(dir, "tmp"), time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	r := &rig{t: t, server: s, web: httptest.NewServer(s.handler()), log: filepath.Join(dir, "log")}
	t.Cleanup(r.web.Close)
	code, err := store.newCode()
	if err != nil {
		t.Fatal(err)
	}
	var got struct{ Key string }
	r.want(200, "POST", "/v1/pair", fmt.Sprintf(`{"code":%q,"name":"Phone"}`, strings.ToLower(code)), &got)
	r.key = got.Key
	return r
}

func (r *rig) want(code int, method, path, body string, into any) string {
	r.t.Helper()
	req, _ := http.NewRequest(method, r.web.URL+path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+r.key)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		r.t.Fatal(err)
	}
	defer res.Body.Close()
	data, _ := io.ReadAll(res.Body)
	if res.StatusCode != code {
		r.t.Fatalf("%s %s: got %d %s, want %d", method, path, res.StatusCode, data, code)
	}
	if into != nil {
		if err := json.Unmarshal(data, into); err != nil {
			r.t.Fatal(err)
		}
	}
	return string(data)
}

func (r *rig) wait(j Job) Job {
	r.t.Helper()
	for range 200 {
		r.want(200, "GET", "/v1/jobs/"+j.ID, "", &j)
		if j.State != "running" {
			return j
		}
		time.Sleep(10 * time.Millisecond)
	}
	r.t.Fatal("transfer never finished")
	return j
}

func (r *rig) calls() string {
	data, _ := os.ReadFile(r.log)
	return string(data)
}

func TestPairing(t *testing.T) {
	r := newRig(t)
	good := r.key
	r.key = "wrong"
	r.want(401, "GET", "/v1/status", "", nil)
	r.want(401, "DELETE", "/v1/items/"+fileUID, "", nil)
	code, _ := r.server.store.newCode()
	for range pairingAttempts {
		r.want(403, "POST", "/v1/pair", `{"code":"AAAA-AAAA"}`, nil)
	}
	r.want(403, "POST", "/v1/pair", fmt.Sprintf(`{"code":%q}`, code), nil)
	r.key = good
	r.want(200, "GET", "/v1/status", "", nil)
	data, _ := os.ReadFile(filepath.Join(r.server.store.dir, "devices.json"))
	if strings.Contains(string(data), good) {
		t.Fatal("the device key is stored in the clear")
	}
	var st state
	json.Unmarshal(data, &st)
	if err := r.server.store.revoke(st.Devices[0].ID); err != nil {
		t.Fatal(err)
	}
	r.want(401, "GET", "/v1/status", "", nil)
}

func TestCodeWorksOnce(t *testing.T) {
	r := newRig(t)
	code, _ := r.server.store.newCode()
	body := fmt.Sprintf(`{"code":%q}`, code)
	r.want(200, "POST", "/v1/pair", body, nil)
	r.want(403, "POST", "/v1/pair", body, nil)
}

func TestListAndChange(t *testing.T) {
	r := newRig(t)
	var got struct {
		ParentID string
		Items    []Item
	}
	r.want(200, "GET", "/v1/items", "", &got)
	if got.ParentID != rootUID || len(got.Items) != 2 || !got.Items[0].IsFolder || got.Items[1].Size != 11 {
		t.Fatalf("unexpected list: %+v", got)
	}
	r.want(201, "POST", "/v1/folders", fmt.Sprintf(`{"parentID":%q,"name":"-New"}`, folderUID), nil)
	r.want(400, "POST", "/v1/folders", `{"name":"a/b"}`, nil)
	r.want(204, "PATCH", "/v1/items/"+fileUID, `{"name":"b.txt"}`, nil)
	r.want(204, "PATCH", "/v1/items/"+fileUID, fmt.Sprintf(`{"parentID":%q}`, folderUID), nil)
	r.want(204, "DELETE", "/v1/items/"+fileUID, "", nil)
	r.want(502, "DELETE", "/v1/items/"+stuckUID, "", nil)
	r.want(403, "DELETE", "/v1/items/"+rootUID, "", nil)
	r.want(403, "DELETE", "/v1/items/root", "", nil)
	if c := r.calls(); !strings.Contains(c, "--|/my-files/"+folderUID+"|-New") || strings.Contains(c, "|delete|") {
		t.Fatalf("unexpected CLI calls:\n%s", c)
	}
}

func TestStaysInsideSharedFolder(t *testing.T) {
	r := newRig(t)
	r.want(403, "GET", "/v1/items?parent="+outsideUID, "", nil)
	r.want(403, "DELETE", "/v1/items/"+outsideUID, "", nil)
	r.want(403, "PATCH", "/v1/items/"+fileUID, fmt.Sprintf(`{"parentID":%q}`, outsideUID), nil)
	r.want(403, "PUT", "/v1/uploads?name=x&parent=..%2F..%2Fdevices", "x", nil)
	r.want(404, "GET", "/v1/items?parent="+uid("z"), "", nil)
	if c := r.calls(); strings.Contains(c, "filesystem|trash") || strings.Contains(c, "filesystem|move") {
		t.Fatalf("changed something outside the folder:\n%s", c)
	}
}

func TestTransfers(t *testing.T) {
	r := newRig(t)
	r.want(409, "GET", "/v1/items/"+fileUID+"/content", "", nil)
	var j Job
	r.want(202, "POST", "/v1/items/"+fileUID+"/download", "", &j)
	if j = r.wait(j); j.State != "done" {
		t.Fatalf("download: %+v", j)
	}
	if got := r.want(200, "GET", "/v1/items/"+fileUID+"/content", "", nil); got != "hello world" {
		t.Fatalf("content %q", got)
	}
	r.server.clean(time.Now().Add(2 * time.Minute))
	r.want(409, "GET", "/v1/items/"+fileUID+"/content", "", nil)

	r.want(202, "PUT", "/v1/uploads?name=.a%5B1%5D%2A.txt&parent="+folderUID, "payload", &j)
	if j = r.wait(j); j.State != "done" {
		t.Fatalf("upload: %+v", j)
	}
	data, _ := os.ReadFile(r.log + ".uploaded")
	if string(data) != ".a[1]*.txt\npayload" {
		t.Fatalf("uploaded %q", data)
	}
	if left, _ := os.ReadDir(r.server.tmp); len(left) != 0 {
		t.Fatalf("decrypted files left behind: %v", left)
	}
}

func TestOneCLIAtATime(t *testing.T) {
	r := newRig(t)
	errs := make(chan string, 8)
	for range 8 {
		go func() {
			req, _ := http.NewRequest("GET", r.web.URL+"/v1/items", nil)
			req.Header.Set("Authorization", "Bearer "+r.key)
			res, err := http.DefaultClient.Do(req)
			if err != nil {
				errs <- err.Error()
				return
			}
			res.Body.Close()
			errs <- res.Status
		}()
	}
	for range 8 {
		if got := <-errs; got != "200 OK" {
			t.Error(got)
		}
	}
}

func TestSignedOut(t *testing.T) {
	r := newRig(t)
	os.WriteFile(r.log+".signedout", nil, 0o600)
	r.want(503, "GET", "/v1/items", "", nil)
}

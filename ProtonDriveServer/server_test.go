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
		rev, size := "rev", 11
		if data, err := os.ReadFile(os.Getenv("FAKE_LOG") + ".saved"); err == nil && id == fileUID {
			rev, size = "rev2", len(data)
		}
		s += fmt.Sprintf(`,"activeRevision":{"uid":%q,"storageSize":40,"claimedSize":%d}`, rev, size)
	}
	return s + "}"
}

// TestMain doubles as a stand-in for the Proton CLI.
func TestMain(m *testing.M) {
	if len(os.Args) < 2 || os.Args[1] != "filesystem" {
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
		extra := ""
		if _, err := os.Stat(log + ".uploaded"); err == nil {
			extra = ",\n" + nodeJSON(uid("u"), rootUID, "a (1).txt", "file")
		}
		fmt.Printf("[\n%s,\n%s%s\n]\n", nodeJSON(folderUID, rootUID, "Docs", "folder"), nodeJSON(fileUID, rootUID, "a.txt", "file"), extra)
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
		if strings.Contains(strings.Join(os.Args, " "), "create-new-revision") {
			os.WriteFile(log+".saved", data, 0o600)
			fmt.Println(`{"transferredItems":1,"skippedItems":0,"failures":[]}`)
			return 0
		}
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
	token  string
	phone  *fakePhone
}

func newRig(t *testing.T) *rig {
	dir := t.TempDir()
	t.Setenv("FAKE_LOG", filepath.Join(dir, "log"))
	store := Store{filepath.Join(dir, "state")}
	s, err := newServer(newProton(os.Args[0], "/my-files"), store, testAttestor(t), filepath.Join(dir, "tmp"), time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	r := &rig{t: t, server: s, web: httptest.NewServer(s.handler()), log: filepath.Join(dir, "log")}
	t.Cleanup(r.web.Close)
	r.phone = newFakePhone(t)
	r.pair(204, r.phone, r.code())
	r.token = r.signIn(200, r.phone)
	return r
}

func (r *rig) code() string {
	code, err := r.server.store.newCode()
	if err != nil {
		r.t.Fatal(err)
	}
	return code
}

func (r *rig) challenge() string {
	var got struct{ Challenge string }
	r.want(200, "POST", "/v1/challenge", "", &got)
	return got.Challenge
}

func (r *rig) pair(want int, p *fakePhone, code string) {
	r.t.Helper()
	c := r.challenge()
	body, _ := json.Marshal(map[string]any{"challenge": c, "code": strings.ToLower(code), "name": "Phone",
		"keyID": p.keyID, "attestation": p.attest(digest(pairingData(c, normalizeCode(code))))})
	r.want(want, "POST", "/v1/pair", string(body), nil)
}

func (r *rig) signed(p *fakePhone, text func(string) []byte) string {
	c := r.challenge()
	body, _ := json.Marshal(map[string]any{"challenge": c, "keyID": p.keyID, "assertion": p.assert(digest(text(c)))})
	return string(body)
}

func (r *rig) signIn(want int, p *fakePhone) string {
	r.t.Helper()
	var got struct{ Token string }
	r.want(want, "POST", "/v1/session", r.signed(p, sessionData), &got)
	return got.Token
}

func (r *rig) unpair(want int, p *fakePhone) {
	r.t.Helper()
	r.want(want, "POST", "/v1/unpair", r.signed(p, unpairData), nil)
}

func (r *rig) want(code int, method, path, body string, into any) string {
	r.t.Helper()
	req, _ := http.NewRequest(method, r.web.URL+path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+r.token)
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
	for range 3000 {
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

func TestStrangersGetNothing(t *testing.T) {
	r := newRig(t)
	good := r.token
	for _, bad := range []string{"", "wrong", hash(good)} {
		r.token = bad
		r.want(401, "GET", "/v1/status", "", nil)
		r.want(401, "GET", "/v1/items", "", nil)
		r.want(401, "DELETE", "/v1/items/"+fileUID, "", nil)
		r.want(401, "PUT", "/v1/uploads?name=x", "x", nil)
		r.want(401, "GET", "/v1/items/"+fileUID+"/content", "", nil)
	}
	r.signIn(403, newFakePhone(t)) // genuine app, but not a paired phone
	if r.calls() != "" {
		t.Fatalf("a stranger reached Proton:\n%s", r.calls())
	}
	r.token = good
	r.want(200, "GET", "/v1/status", "", nil)
}

func TestPairingCodes(t *testing.T) {
	r := newRig(t)
	r.unpair(204, r.phone)
	code := r.code()
	fake := newFakePhone(t)
	fake.appID = "OTHERTEAM1.com.example"
	for range pairingAttempts + 1 { // not our app, so these don't use up the attempts
		r.pair(403, fake, "AAAA-AAAA")
	}
	phone := newFakePhone(t)
	r.pair(204, phone, code)
	r.unpair(204, phone)
	r.pair(403, newFakePhone(t), code) // a code works once

	code = r.code()
	for range pairingAttempts {
		r.pair(403, newFakePhone(t), "AAAA-AAAA")
	}
	r.pair(403, newFakePhone(t), code)
}

func TestOnlyOnePhone(t *testing.T) {
	r := newRig(t)
	second := newFakePhone(t)
	if _, err := r.server.store.newCode(); err != errTaken {
		t.Fatalf("made a code while a phone is paired: %v", err)
	}
	r.pair(409, second, "AAAA-AAAA")
	r.unpair(403, second)
	thief := newFakePhone(t)
	thief.keyID, thief.counter = r.phone.keyID, 100
	r.unpair(401, thief)
	// A sign-in signature can't be used to unpair.
	r.want(401, "POST", "/v1/unpair", r.signed(r.phone, sessionData), nil)
	r.want(200, "GET", "/v1/status", "", nil)

	r.unpair(204, r.phone)
	r.want(401, "GET", "/v1/status", "", nil)
	r.signIn(403, r.phone)
	code := r.code()
	r.pair(204, second, code)
	r.token = r.signIn(200, second)
	r.want(200, "GET", "/v1/status", "", nil)
	r.signIn(403, r.phone)
}

func TestPhonesRacingToPair(t *testing.T) {
	r := newRig(t)
	r.unpair(204, r.phone)
	code := normalizeCode(r.code())
	results := make(chan error, 8)
	for i := range 8 {
		go func() { results <- r.server.store.pair(code, "Phone", []byte{byte(i)}, nil) }()
	}
	won := 0
	for range 8 {
		if <-results == nil {
			won++
		}
	}
	if won != 1 {
		t.Fatalf("%d phones paired", won)
	}
}

func TestSessions(t *testing.T) {
	r := newRig(t)
	body := r.signed(r.phone, sessionData)
	r.want(200, "POST", "/v1/session", body, nil)
	r.want(401, "POST", "/v1/session", body, nil) // replay
	r.want(401, "POST", "/v1/session", `{"challenge":"made-up"}`, nil)

	thief := newFakePhone(t)
	thief.keyID = r.phone.keyID // knows the ID, not the key
	thief.counter = 100
	r.signIn(401, thief)

	r.server.mu.Lock()
	for k, v := range r.server.sessions {
		v.expires = time.Now().Add(-time.Second)
		r.server.sessions[k] = v
	}
	r.server.mu.Unlock()
	r.want(401, "GET", "/v1/status", "", nil)
	r.token = r.signIn(200, r.phone)
	r.want(200, "GET", "/v1/status", "", nil)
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
			req.Header.Set("Authorization", "Bearer "+r.token)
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

func TestSaveNewVersion(t *testing.T) {
	r := newRig(t)
	url := "/v1/items/" + fileUID + "/content"
	r.want(400, "PUT", url, "x", nil)
	r.want(409, "PUT", url+"?revision=old", "x", nil)
	r.want(400, "PUT", "/v1/items/"+folderUID+"/content?revision=rev", "x", nil)
	r.want(403, "PUT", "/v1/items/"+outsideUID+"/content?revision=rev", "x", nil)

	var j Job
	r.want(202, "POST", "/v1/items/"+fileUID+"/download", "", &j)
	if j = r.wait(j); j.Revision != "rev" {
		t.Fatalf("download: %+v", j)
	}
	j = Job{}
	r.want(202, "PUT", url+"?revision=rev", "edited", &j)
	if j = r.wait(j); j.State != "done" || j.Item == nil || j.Item.ID != fileUID || j.Item.Revision != "rev2" {
		t.Fatalf("save: %+v", j)
	}
	r.want(409, "GET", url, "", nil) // the old contents are gone from the server
	r.want(409, "PUT", url+"?revision=rev", "late edit", nil)
	if data, _ := os.ReadFile(r.log + ".saved"); string(data) != "edited" {
		t.Fatalf("saved %q", data)
	}
}

func TestConfirmedUpload(t *testing.T) {
	r := newRig(t)
	var j Job
	r.want(202, "PUT", "/v1/uploads?confirm=1&name=a.txt", "hello world", &j)
	if j = r.wait(j); j.State != "done" || j.Item == nil || j.Item.ID != uid("u") {
		t.Fatalf("upload: %+v", j)
	}
	// The same listing no longer holds a new file, so this can't be confirmed.
	j = Job{}
	r.want(202, "PUT", "/v1/uploads?confirm=1&name=a.txt", "hello world", &j)
	if j = r.wait(j); j.State != "failed" || j.Item != nil {
		t.Fatalf("unconfirmed upload: %+v", j)
	}
}

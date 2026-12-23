package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	quickTimeout    = 3 * time.Minute
	transferTimeout = 6 * time.Hour
	jobLifetime     = time.Hour
	sessionLifetime = 15 * time.Minute
	sessionLimit    = 100
)

// Job is one transfer between this server and Proton Drive.
type Job struct {
	ID     string `json:"id"`
	State  string `json:"state"` // running, done or failed
	Bytes  int64  `json:"bytes"`
	Total  int64  `json:"total"`
	Error  string `json:"error,omitempty"`
	ended  time.Time
	itemID string
	dir    string
}

type session struct {
	device  string
	expires time.Time
}

type Server struct {
	proton *Proton
	store  Store
	attest *Attestor
	ask    *Challenger
	tmp    string
	keep   time.Duration // how long a decrypted download stays on disk

	mu        sync.Mutex
	jobs      map[string]*Job
	downloads map[string]*Job    // by item ID
	sessions  map[string]session // by token hash
}

func newServer(p *Proton, store Store, attest *Attestor, tmp string, keep time.Duration) (*Server, error) {
	// Decrypted files left by a crash or power cut must not survive a restart.
	if err := os.RemoveAll(tmp); err != nil {
		return nil, err
	}
	if err := os.MkdirAll(tmp, 0o700); err != nil {
		return nil, err
	}
	return &Server{proton: p, store: store, attest: attest, ask: newChallenger(), tmp: tmp, keep: keep,
		jobs: map[string]*Job{}, downloads: map[string]*Job{}, sessions: map[string]session{}}, nil
}

func (s *Server) handler() http.Handler {
	private := http.NewServeMux()
	private.HandleFunc("GET /v1/status", s.status)
	private.HandleFunc("GET /v1/items", s.list)
	private.HandleFunc("POST /v1/folders", s.createFolder)
	private.HandleFunc("PATCH /v1/items/{id}", s.update)
	private.HandleFunc("DELETE /v1/items/{id}", s.trash)
	private.HandleFunc("PUT /v1/uploads", s.upload)
	private.HandleFunc("POST /v1/items/{id}/download", s.download)
	private.HandleFunc("GET /v1/items/{id}/content", s.content)
	private.HandleFunc("GET /v1/jobs/{id}", s.job)

	// Anyone on the internet can reach these four, so they stay small and
	// never touch Proton Drive.
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/challenge", public(func(w http.ResponseWriter, r *http.Request) {
		reply(w, http.StatusOK, map[string]string{"challenge": s.ask.issue(time.Now())})
	}))
	mux.HandleFunc("POST /v1/pair", public(s.pair))
	mux.HandleFunc("POST /v1/session", public(s.signIn))
	mux.HandleFunc("POST /v1/unpair", public(s.unpair))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || !s.signedIn(token) {
			fail(w, http.StatusUnauthorized, "Sign in again.")
			return
		}
		private.ServeHTTP(w, r)
	})
	return mux
}

func public(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		http.NewResponseController(w).SetReadDeadline(time.Now().Add(15 * time.Second))
		next(w, r)
	}
}

func (s *Server) signedIn(token string) bool {
	s.mu.Lock()
	current, ok := s.sessions[hash(token)]
	s.mu.Unlock()
	return ok && time.Now().Before(current.expires) && s.store.paired(current.device)
}

func reply(w http.ResponseWriter, code int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(value)
}

func fail(w http.ResponseWriter, code int, message string) {
	reply(w, code, map[string]string{"error": message})
}

func failWith(w http.ResponseWriter, err error) {
	code := http.StatusBadGateway
	switch {
	case errors.Is(err, errSignedOut):
		code = http.StatusServiceUnavailable
	case errors.Is(err, errNotFound):
		code = http.StatusNotFound
	case errors.Is(err, errOutside):
		code = http.StatusForbidden
	case errors.Is(err, context.DeadlineExceeded):
		code, err = http.StatusGatewayTimeout, errors.New("Proton Drive took too long to answer")
	}
	fail(w, code, err.Error())
}

func readJSON(w http.ResponseWriter, r *http.Request, into any) bool {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(into); err != nil {
		fail(w, http.StatusBadRequest, "The request wasn't readable.")
		return false
	}
	return true
}

func validName(name string) bool {
	return name != "" && name != "." && name != ".." && len(name) <= 255 &&
		utf8.ValidString(name) && !strings.ContainsAny(name, "/\\\x00")
}

func (s *Server) pair(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Challenge, Code, Name string
		KeyID, Attestation    []byte
	}
	if !readJSON(w, r, &body) {
		return
	}
	code := normalizeCode(body.Code)
	if !s.ask.valid(body.Challenge, time.Now()) {
		fail(w, http.StatusForbidden, "That took too long. Try again.")
		return
	}
	publicKey, err := s.attest.attest(body.Attestation, body.KeyID, digest(pairingData(body.Challenge, code)))
	if err != nil {
		log.Printf("refused pairing: %v", err)
		fail(w, http.StatusForbidden, "The server couldn't confirm that this is your copy of Sakura.")
		return
	}
	name := strings.TrimSpace(body.Name)
	if name == "" || len(name) > 100 || !utf8.ValidString(name) {
		name = "Sakura"
	}
	err = s.store.pair(code, name, body.KeyID, publicKey)
	if errors.Is(err, errPairing) {
		fail(w, http.StatusForbidden, "That code is wrong or has expired. Create a new one on the server.")
		return
	}
	if errors.Is(err, errTaken) {
		fail(w, http.StatusConflict, "Another phone is already paired. Unpair it in Sakura on that phone first.")
		return
	}
	if err != nil {
		log.Printf("pairing: %v", err)
		fail(w, http.StatusInternalServerError, "The server couldn't save the pairing.")
		return
	}
	log.Print("paired a phone")
	w.WriteHeader(http.StatusNoContent)
}

// prove reads a request signed by the paired phone's key and answers failures.
func (s *Server) prove(w http.ResponseWriter, r *http.Request, unpair bool, text func(string) []byte) (string, bool) {
	var body struct {
		Challenge        string
		KeyID, Assertion []byte
	}
	if !readJSON(w, r, &body) {
		return "", false
	}
	if !s.ask.valid(body.Challenge, time.Now()) {
		fail(w, http.StatusUnauthorized, "That took too long. Try again.")
		return "", false
	}
	phone, err := s.store.prove(body.KeyID, unpair, func(d Device) (uint32, error) {
		return s.attest.assert(body.Assertion, d.PublicKey, digest(text(body.Challenge)), d.Counter)
	})
	switch {
	case err == nil:
		return phone, true
	case errors.Is(err, errUnpaired):
		fail(w, http.StatusForbidden, "This phone isn't paired with the server.")
	case errors.Is(err, errAttest):
		log.Printf("refused a signed request: %v", err)
		fail(w, http.StatusUnauthorized, "The server couldn't confirm that this is your copy of Sakura.")
	default:
		log.Printf("checking a signed request: %v", err)
		fail(w, http.StatusInternalServerError, "The server couldn't check this phone.")
	}
	return "", false
}

// unpair needs its own signature from the phone. A sign-in token isn't enough.
func (s *Server) unpair(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.prove(w, r, true, unpairData); !ok {
		return
	}
	s.mu.Lock()
	clear(s.sessions)
	s.mu.Unlock()
	log.Print("the phone unpaired itself")
	w.WriteHeader(http.StatusNoContent)
}

// signIn trades an App Attest assertion for a short-lived token.
func (s *Server) signIn(w http.ResponseWriter, r *http.Request) {
	device, ok := s.prove(w, r, false, sessionData)
	if !ok {
		return
	}
	raw := make([]byte, 32)
	rand.Read(raw)
	token := hex.EncodeToString(raw)
	s.mu.Lock()
	if len(s.sessions) >= sessionLimit {
		clear(s.sessions) // the phone just signs in again
	}
	s.sessions[hash(token)] = session{device, time.Now().Add(sessionLifetime)}
	s.mu.Unlock()
	reply(w, http.StatusOK, map[string]any{"token": token, "expiresIn": int(sessionLifetime.Seconds())})
}

func (s *Server) status(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), quickTimeout)
	defer cancel()
	id, err := s.proton.rootItemID(ctx)
	if err != nil {
		failWith(w, err)
		return
	}
	reply(w, http.StatusOK, map[string]any{"version": 1, "rootID": id})
}

// target reads an item ID and confirms that it is inside the shared folder.
func (s *Server) target(ctx context.Context, w http.ResponseWriter, id string, allowRoot bool) (string, bool) {
	root, err := s.proton.rootItemID(ctx)
	if err == nil {
		if id == "" || id == "root" {
			id = root
		}
		if id == root && !allowRoot {
			fail(w, http.StatusForbidden, "The top folder can't be changed.")
			return "", false
		}
		err = s.proton.authorize(ctx, id)
	}
	if err != nil {
		failWith(w, err)
		return "", false
	}
	return id, true
}

func (s *Server) list(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), quickTimeout)
	defer cancel()
	id, ok := s.target(ctx, w, r.URL.Query().Get("parent"), true)
	if !ok {
		return
	}
	items, err := s.proton.list(ctx, id)
	if err != nil {
		failWith(w, err)
		return
	}
	reply(w, http.StatusOK, map[string]any{"parentID": id, "items": items})
}

// Changes finish even if the phone disconnects midway, so they don't use r.Context().
func changeContext() (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), quickTimeout)
}

func (s *Server) createFolder(w http.ResponseWriter, r *http.Request) {
	var body struct{ ParentID, Name string }
	if !readJSON(w, r, &body) {
		return
	}
	if !validName(body.Name) {
		fail(w, http.StatusBadRequest, "That name can't be used.")
		return
	}
	ctx, cancel := changeContext()
	defer cancel()
	parent, ok := s.target(ctx, w, body.ParentID, true)
	if !ok {
		return
	}
	item, err := s.proton.node(ctx, "create-folder", nodePath(parent), body.Name)
	if err != nil {
		failWith(w, err)
		return
	}
	item.ParentID = parent
	s.proton.remember(item.ID, parent)
	reply(w, http.StatusCreated, item)
}

func (s *Server) update(w http.ResponseWriter, r *http.Request) {
	var body struct{ Name, ParentID *string }
	if !readJSON(w, r, &body) {
		return
	}
	if (body.Name == nil) == (body.ParentID == nil) {
		fail(w, http.StatusBadRequest, "Send either a new name or a new folder.")
		return
	}
	if body.Name != nil && !validName(*body.Name) {
		fail(w, http.StatusBadRequest, "That name can't be used.")
		return
	}
	ctx, cancel := changeContext()
	defer cancel()
	id, ok := s.target(ctx, w, r.PathValue("id"), false)
	if !ok {
		return
	}
	var err error
	if body.Name != nil {
		_, err = s.proton.node(ctx, "rename", nodePath(id), *body.Name)
	} else {
		parent, ok := s.target(ctx, w, *body.ParentID, true)
		if !ok {
			return
		}
		err = s.proton.change(ctx, "move", id, nodePath(parent))
	}
	if err != nil {
		failWith(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) trash(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := changeContext()
	defer cancel()
	id, ok := s.target(ctx, w, r.PathValue("id"), false)
	if !ok {
		return
	}
	if err := s.proton.change(ctx, "trash", id); err != nil {
		failWith(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) newJob(itemID string, total int64) (*Job, error) {
	raw := make([]byte, 16)
	rand.Read(raw)
	dir, err := os.MkdirTemp(s.tmp, "transfer-")
	if err != nil {
		return nil, err
	}
	return &Job{ID: hex.EncodeToString(raw), State: "running", Total: total, itemID: itemID, dir: dir}, nil
}

func (s *Server) finish(j *Job, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	j.ended = time.Now()
	if err != nil {
		j.State, j.Error = "failed", err.Error()
		return
	}
	j.State, j.Bytes = "done", j.Total
}

// The CLI expands * ? [ { in local paths. The file is alone in its folder, so
// a ? in place of each of those characters still matches only that file.
var globSafe = strings.NewReplacer("*", "?", "[", "?", "{", "?")

func (s *Server) upload(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	if !validName(name) {
		fail(w, http.StatusBadRequest, "That name can't be used.")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), quickTimeout)
	defer cancel()
	parent, ok := s.target(ctx, w, r.URL.Query().Get("parent"), true)
	if !ok {
		return
	}
	j, err := s.newJob("", 0)
	if err == nil {
		j.Total, err = receive(r, filepath.Join(j.dir, name))
	}
	if err != nil {
		if j != nil {
			os.RemoveAll(j.dir)
		}
		log.Printf("receiving upload: %v", err)
		fail(w, http.StatusInternalServerError, "The server didn't receive the whole file.")
		return
	}
	s.mu.Lock()
	s.jobs[j.ID] = j
	view := *j
	s.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), transferTimeout)
		defer cancel()
		err := s.proton.transfer(ctx, "upload", []string{"--file-conflict-strategy", "rename"},
			filepath.Join(j.dir, globSafe.Replace(name)), nodePath(parent))
		os.RemoveAll(j.dir)
		s.finish(j, err)
	}()
	reply(w, http.StatusAccepted, view)
}

func receive(r *http.Request, path string) (int64, error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, err
	}
	n, err := io.Copy(f, r.Body)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil && r.ContentLength >= 0 && n != r.ContentLength {
		err = io.ErrUnexpectedEOF
	}
	return n, err
}

func (s *Server) download(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), quickTimeout)
	defer cancel()
	id, ok := s.target(ctx, w, r.PathValue("id"), false)
	if !ok {
		return
	}
	s.mu.Lock()
	if j := s.downloads[id]; j != nil && j.State != "failed" {
		view := *j
		s.mu.Unlock()
		reply(w, http.StatusAccepted, view)
		return
	}
	s.mu.Unlock()

	n, err := s.proton.info(ctx, nodePath(id))
	if err != nil {
		failWith(w, err)
		return
	}
	if n.Type != "file" {
		fail(w, http.StatusBadRequest, "Only files can be downloaded.")
		return
	}
	j, err := s.newJob(id, n.item().Size)
	if err != nil {
		log.Printf("starting download: %v", err)
		fail(w, http.StatusInternalServerError, "The server has no room for that file.")
		return
	}
	s.mu.Lock()
	if other := s.downloads[id]; other != nil && other.State != "failed" {
		view := *other
		s.mu.Unlock()
		os.RemoveAll(j.dir)
		reply(w, http.StatusAccepted, view)
		return
	}
	s.jobs[j.ID], s.downloads[id] = j, j
	view := *j
	s.mu.Unlock()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), transferTimeout)
		defer cancel()
		err := s.proton.transfer(ctx, "download", []string{"--file-conflict-strategy", "remove"}, nodePath(id), j.dir)
		if err == nil {
			_, err = onlyFile(j.dir)
		}
		if err != nil {
			os.RemoveAll(j.dir)
		}
		s.finish(j, err)
	}()
	reply(w, http.StatusAccepted, view)
}

func onlyFile(dir string) (string, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return "", err
	}
	if len(entries) != 1 || !entries[0].Type().IsRegular() {
		return "", errors.New("Proton Drive did not deliver the file")
	}
	return filepath.Join(dir, entries[0].Name()), nil
}

func (s *Server) content(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	j := s.downloads[r.PathValue("id")]
	ready := j != nil && j.State == "done"
	if ready {
		j.ended = time.Now() // reading a file keeps it around a little longer
	}
	s.mu.Unlock()
	if !ready {
		fail(w, http.StatusConflict, "That file isn't ready yet.")
		return
	}
	path, err := onlyFile(j.dir)
	if err != nil {
		fail(w, http.StatusConflict, "That file isn't ready yet.")
		return
	}
	f, err := os.Open(path)
	if err != nil {
		fail(w, http.StatusConflict, "That file isn't ready yet.")
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		fail(w, http.StatusInternalServerError, "The server couldn't read that file.")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": filepath.Base(path)}))
	http.ServeContent(w, r, path, info.ModTime(), f)
}

func (s *Server) job(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	j := s.jobs[r.PathValue("id")]
	if j == nil {
		s.mu.Unlock()
		fail(w, http.StatusNotFound, "That transfer is no longer listed.")
		return
	}
	view := *j
	s.mu.Unlock()
	if view.State == "running" && view.itemID != "" {
		view.Bytes = min(folderSize(view.dir), view.Total)
	}
	reply(w, http.StatusOK, view)
}

func folderSize(dir string) (total int64) {
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if info, err := e.Info(); err == nil {
			total += info.Size()
		}
	}
	return total
}

// clean erases decrypted downloads after s.keep and forgets old transfers.
func (s *Server) clean(now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for id, j := range s.downloads {
		if j.State == "failed" || j.State == "done" && now.Sub(j.ended) > s.keep {
			os.RemoveAll(j.dir)
			delete(s.downloads, id)
		}
	}
	for token, current := range s.sessions {
		if now.After(current.expires) {
			delete(s.sessions, token)
		}
	}
	for id, j := range s.jobs {
		if j.State != "running" && now.Sub(j.ended) > jobLifetime {
			delete(s.jobs, id)
		}
	}
}

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

var (
	errSignedOut = errors.New("the server is signed out of Proton Drive")
	errNotFound  = errors.New("that item is no longer in Proton Drive")
	errOutside   = errors.New("that item is outside the shared Proton Drive folder")
	// Same shape the Proton CLI accepts as a node UID inside a path.
	uidPattern = regexp.MustCompile(`^([a-zA-Z0-9=_-]{88,108}|[a-zA-Z0-9_-]{22})~([a-zA-Z0-9=_-]{88,108}|[a-zA-Z0-9_-]{22})$`)
)

// Item is what Sakura sees for one file or folder.
type Item struct {
	ID         string     `json:"id"`
	ParentID   string     `json:"parentID,omitempty"`
	Name       string     `json:"name"`
	IsFolder   bool       `json:"isFolder"`
	Size       int64      `json:"size"`
	MediaType  string     `json:"mediaType,omitempty"`
	ModifiedAt *time.Time `json:"modifiedAt,omitempty"`
	Revision   string     `json:"revision,omitempty"` // changes whenever the file's contents do
}

type protonNode struct {
	UID       string `json:"uid"`
	ParentUID string `json:"parentUid"`
	Name      struct {
		OK    bool   `json:"ok"`
		Value string `json:"value"`
	} `json:"name"`
	Type             string     `json:"type"`
	MediaType        string     `json:"mediaType"`
	ModificationTime *time.Time `json:"modificationTime"`
	TrashTime        *time.Time `json:"trashTime"`
	ActiveRevision   *struct {
		UID                     string     `json:"uid"`
		StorageSize             int64      `json:"storageSize"`
		ClaimedSize             *int64     `json:"claimedSize"`
		ClaimedModificationTime *time.Time `json:"claimedModificationTime"`
	} `json:"activeRevision"`
}

func (n protonNode) item() Item {
	it := Item{ID: n.UID, ParentID: n.ParentUID, Name: n.Name.Value, IsFolder: n.Type == "folder",
		MediaType: n.MediaType, ModifiedAt: n.ModificationTime}
	if !n.Name.OK || it.Name == "" {
		it.Name = "Unreadable name"
	}
	if r := n.ActiveRevision; r != nil {
		it.Revision = r.UID
		it.Size = r.StorageSize
		if r.ClaimedSize != nil {
			it.Size = *r.ClaimedSize
		}
		if r.ClaimedModificationTime != nil {
			it.ModifiedAt = r.ClaimedModificationTime
		}
	}
	return it
}

// Proton runs the official Proton Drive CLI.
//
// Calls run strictly one at a time. Each CLI process refreshes the login
// session by itself, and if two processes refresh with the same token the
// loser signs the account out and deletes the saved session.
type Proton struct {
	bin  string
	root string // CLI path of the shared folder, such as /my-files
	turn chan struct{}

	mu      sync.Mutex
	rootID  string
	parents map[string]string
}

func newProton(bin, root string) *Proton {
	return &Proton{bin: bin, root: root, turn: make(chan struct{}, 1), parents: map[string]string{}}
}

func (p *Proton) run(ctx context.Context, command string, options []string, args ...string) ([]byte, error) {
	select {
	case p.turn <- struct{}{}:
		defer func() { <-p.turn }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	argv := append([]string{"filesystem", command, "--json"}, options...)
	argv = append(append(argv, "--"), args...)
	cmd := exec.CommandContext(ctx, p.bin, argv...)
	cmd.WaitDelay = 5 * time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return stdout.Bytes(), classify(strings.TrimSpace(stderr.String()), err)
	}
	return stdout.Bytes(), nil
}

func classify(message string, err error) error {
	switch {
	case strings.Contains(message, "You need to login first"):
		return errSignedOut
	case strings.Contains(message, "Node not found"):
		return errNotFound
	case message == "":
		return fmt.Errorf("Proton Drive CLI failed: %w", err)
	}
	first, _, _ := strings.Cut(message, "\n")
	return errors.New(first)
}

func nodePath(id string) string { return "/my-files/" + id }

func (p *Proton) info(ctx context.Context, path string) (protonNode, error) {
	var n protonNode
	out, err := p.run(ctx, "info", nil, path)
	if err != nil {
		return n, err
	}
	if err := json.Unmarshal(out, &n); err != nil || n.UID == "" {
		return n, errors.New("Proton Drive CLI returned an unexpected reply")
	}
	if n.TrashTime != nil {
		return n, errNotFound
	}
	return n, nil
}

func (p *Proton) rootItemID(ctx context.Context) (string, error) {
	p.mu.Lock()
	id := p.rootID
	p.mu.Unlock()
	if id != "" {
		return id, nil
	}
	n, err := p.info(ctx, p.root)
	if err != nil {
		return "", err
	}
	p.mu.Lock()
	p.rootID = n.UID
	p.mu.Unlock()
	return n.UID, nil
}

// authorize confirms that id is the shared folder or something inside it.
func (p *Proton) authorize(ctx context.Context, id string) error {
	root, err := p.rootItemID(ctx)
	if err != nil {
		return err
	}
	for depth := 0; depth < 200; depth++ {
		if id == root {
			return nil
		}
		if !uidPattern.MatchString(id) {
			return errOutside
		}
		p.mu.Lock()
		parent, known := p.parents[id]
		p.mu.Unlock()
		if !known {
			n, err := p.info(ctx, nodePath(id))
			if err != nil {
				return err
			}
			parent = n.ParentUID
			p.remember(id, parent)
		}
		if parent == "" {
			return errOutside
		}
		id = parent
	}
	return errOutside
}

func (p *Proton) remember(id, parent string) {
	p.mu.Lock()
	p.parents[id] = parent
	p.mu.Unlock()
}

func (p *Proton) forget(id string) {
	p.mu.Lock()
	delete(p.parents, id)
	p.mu.Unlock()
}

func (p *Proton) list(ctx context.Context, id string) ([]Item, error) {
	out, err := p.run(ctx, "list", nil, nodePath(id))
	if err != nil {
		return nil, err
	}
	var nodes []protonNode
	if err := json.Unmarshal(out, &nodes); err != nil {
		return nil, errors.New("Proton Drive CLI returned an unexpected reply")
	}
	items := make([]Item, 0, len(nodes))
	for _, n := range nodes {
		if n.UID == "" || n.TrashTime != nil {
			continue
		}
		p.remember(n.UID, id)
		it := n.item()
		it.ParentID = id
		items = append(items, it)
	}
	return items, nil
}

func (p *Proton) node(ctx context.Context, command string, args ...string) (Item, error) {
	out, err := p.run(ctx, command, nil, args...)
	if err != nil {
		return Item{}, err
	}
	var n protonNode
	if err := json.Unmarshal(out, &n); err != nil || n.UID == "" {
		return Item{}, errors.New("Proton Drive CLI returned an unexpected reply")
	}
	return n.item(), nil
}

// change runs trash or move, which exit successfully even when an item failed.
func (p *Proton) change(ctx context.Context, command, id string, args ...string) error {
	out, err := p.run(ctx, command, nil, append([]string{nodePath(id)}, args...)...)
	if err != nil {
		return err
	}
	var results []struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal(out, &results); err != nil || len(results) != 1 || !results[0].OK {
		return fmt.Errorf("Proton Drive could not %s that item", command)
	}
	p.forget(id)
	return nil
}

type transferSummary struct {
	TransferredItems int `json:"transferredItems"`
	SkippedItems     int `json:"skippedItems"`
	Failures         []struct {
		Error string `json:"error"`
	} `json:"failures"`
}

// transfer reports skipped when Proton Drive already had the same contents.
func (p *Proton) transfer(ctx context.Context, command string, options []string, args ...string) (skipped bool, err error) {
	out, err := p.run(ctx, command, options, args...)
	var s transferSummary
	parsed := json.Unmarshal(out, &s) == nil
	if parsed && len(s.Failures) > 0 {
		return false, errors.New(s.Failures[0].Error)
	}
	if err != nil {
		return false, err
	}
	if !parsed || s.TransferredItems+s.SkippedItems == 0 {
		return false, fmt.Errorf("Proton Drive did not confirm the %s", command)
	}
	return s.TransferredItems == 0, nil
}

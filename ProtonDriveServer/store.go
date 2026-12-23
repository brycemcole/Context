package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	pairingLifetime = 10 * time.Minute
	pairingAttempts = 5
	codeAlphabet    = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" // 32 symbols, no I, O, 0 or 1
)

var (
	errPairing  = errors.New("that code is wrong or has expired")
	errUnpaired = errors.New("this device isn't paired with the server")
)

// Device is a paired copy of Sakura. Its private key never leaves the phone.
type Device struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	KeyID     []byte    `json:"keyID"`
	PublicKey []byte    `json:"publicKey"`
	Counter   uint32    `json:"counter"`
	PairedAt  time.Time `json:"pairedAt"`
}

type state struct {
	Devices []Device `json:"devices"`
	Pairing *struct {
		CodeHash string    `json:"codeHash"`
		Expires  time.Time `json:"expires"`
		Attempts int       `json:"attempts"`
	} `json:"pairing,omitempty"`
}

// Store keeps paired devices. The file is shared by the running server and the
// pair, devices and revoke commands, so every access takes a file lock.
type Store struct{ dir string }

func (s Store) with(write bool, fn func(*state) error) error {
	if err := os.MkdirAll(s.dir, 0o700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(s.dir, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	path := filepath.Join(s.dir, "devices.json")
	var st state
	data, err := os.ReadFile(path)
	if err == nil {
		err = json.Unmarshal(data, &st)
	} else if errors.Is(err, os.ErrNotExist) {
		err = nil
	}
	if err != nil {
		return err
	}
	result := fn(&st)
	if !write {
		return result
	}
	data, err = json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(path+".new", data, 0o600); err != nil {
		return err
	}
	if err := os.Rename(path+".new", path); err != nil {
		return err
	}
	return result
}

func hash(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:])
}

func same(a, b string) bool { return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1 }

func (s Store) newCode() (string, error) {
	raw := make([]byte, 8)
	rand.Read(raw)
	for i := range raw {
		raw[i] = codeAlphabet[raw[i]%32]
	}
	code := string(raw)
	err := s.with(true, func(st *state) error {
		st.Pairing = &struct {
			CodeHash string    `json:"codeHash"`
			Expires  time.Time `json:"expires"`
			Attempts int       `json:"attempts"`
		}{hash(code), time.Now().Add(pairingLifetime), 0}
		return nil
	})
	return code[:4] + "-" + code[4:], err
}

func normalizeCode(code string) string {
	return strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(code))
}

// pair adds a device whose App Attest key has already been verified, so only
// a genuine copy of the app can use up the attempts.
func (s Store) pair(code, name string, keyID, publicKey []byte) error {
	return s.with(true, func(st *state) error {
		p := st.Pairing
		if p == nil || time.Now().After(p.Expires) {
			st.Pairing = nil
			return errPairing
		}
		if !same(p.CodeHash, hash(code)) {
			if p.Attempts++; p.Attempts >= pairingAttempts {
				st.Pairing = nil
			}
			return errPairing
		}
		st.Pairing = nil
		id := make([]byte, 4)
		rand.Read(id)
		st.Devices = append(st.Devices, Device{hex.EncodeToString(id), name, keyID, publicKey, 0, time.Now().UTC()})
		return nil
	})
}

// signIn runs check on the device that owns keyID and saves the new counter.
func (s Store) signIn(keyID []byte, check func(Device) (uint32, error)) (string, error) {
	// Look first without writing, so strangers can't make the server rewrite its file.
	known := false
	err := s.with(false, func(st *state) error {
		for _, d := range st.Devices {
			known = known || bytes.Equal(d.KeyID, keyID)
		}
		return nil
	})
	if err != nil {
		return "", err
	}
	if !known {
		return "", errUnpaired
	}
	var id string
	err = s.with(true, func(st *state) error {
		for i, d := range st.Devices {
			if bytes.Equal(d.KeyID, keyID) {
				counter, err := check(d)
				if err != nil {
					return err
				}
				st.Devices[i].Counter, id = counter, d.ID
				return nil
			}
		}
		return errUnpaired
	})
	return id, err
}

func (s Store) paired(id string) bool {
	found := false
	err := s.with(false, func(st *state) error {
		for _, d := range st.Devices {
			found = found || d.ID == id
		}
		return nil
	})
	return err == nil && found
}

func (s Store) revoke(id string) error {
	return s.with(true, func(st *state) error {
		for i, d := range st.Devices {
			if d.ID == id {
				st.Devices = append(st.Devices[:i], st.Devices[i+1:]...)
				return nil
			}
		}
		return errors.New("no paired device has that ID")
	})
}

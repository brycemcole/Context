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
	errTaken    = errors.New("a phone is already paired; unpair it in Sakura on that phone first")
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
	Device  *Device `json:"device,omitempty"`
	Pairing *struct {
		CodeHash string    `json:"codeHash"`
		Expires  time.Time `json:"expires"`
		Attempts int       `json:"attempts"`
	} `json:"pairing,omitempty"`
}

// Store keeps the one paired phone. The file is shared by the running server
// and the pair and status commands, so every access takes a file lock.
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
	path := filepath.Join(s.dir, "phone.json")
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
		if st.Device != nil {
			return errTaken
		}
		st.Pairing = &struct {
			CodeHash string    `json:"codeHash"`
			Expires  time.Time `json:"expires"`
			Attempts int       `json:"attempts"`
		}{hash(code), time.Now().Add(pairingLifetime), 0}
		return nil
	})
	if err != nil {
		return "", err
	}
	return code[:4] + "-" + code[4:], nil
}

func normalizeCode(code string) string {
	return strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(code))
}

// pair accepts a phone whose App Attest key has already been verified, so only
// a genuine copy of the app can use up the attempts. There is only ever one:
// a second phone is refused until the first one unpairs itself.
func (s Store) pair(code, name string, keyID, publicKey []byte) error {
	return s.with(true, func(st *state) error {
		if st.Device != nil {
			st.Pairing = nil
			return errTaken
		}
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
		id := make([]byte, 8)
		rand.Read(id)
		st.Device = &Device{hex.EncodeToString(id), name, keyID, publicKey, 0, time.Now().UTC()}
		return nil
	})
}

// prove runs check on the paired phone if it owns keyID, then saves the new
// counter or, for unpair, removes the phone. It returns the phone's ID.
func (s Store) prove(keyID []byte, unpair bool, check func(Device) (uint32, error)) (string, error) {
	// Look first without writing, so strangers can't make the server rewrite its file.
	owner := func(st *state) error {
		if st.Device == nil || !bytes.Equal(st.Device.KeyID, keyID) {
			return errUnpaired
		}
		return nil
	}
	if err := s.with(false, owner); err != nil {
		return "", err
	}
	var id string
	err := s.with(true, func(st *state) error {
		if err := owner(st); err != nil {
			return err
		}
		counter, err := check(*st.Device)
		if err != nil {
			return err
		}
		id, st.Device.Counter = st.Device.ID, counter
		if unpair {
			st.Device = nil
		}
		return nil
	})
	return id, err
}

func (s Store) paired(id string) bool {
	return s.with(false, func(st *state) error {
		if st.Device == nil || st.Device.ID != id {
			return errUnpaired
		}
		return nil
	}) == nil
}

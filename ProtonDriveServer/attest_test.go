package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"math/big"
	"os"
	"sync"
	"testing"
	"time"
)

const testApp = "TEAM123456.com.example.app"

type authority struct {
	key  *ecdsa.PrivateKey
	cert *x509.Certificate
}

func (a *authority) issue(public *ecdsa.PublicKey, isCA bool, extra ...pkix.Extension) *x509.Certificate {
	template := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: "test"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: isCA, BasicConstraintsValid: true, ExtraExtensions: extra}
	if isCA {
		template.KeyUsage = x509.KeyUsageCertSign
	}
	parent := a.cert
	if parent == nil {
		parent = template
	}
	der, err := x509.CreateCertificate(rand.Reader, template, parent, public, a.key)
	if err != nil {
		panic(err)
	}
	cert, _ := x509.ParseCertificate(der)
	return cert
}

func newKey() *ecdsa.PrivateKey {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	return key
}

var testRoot = sync.OnceValue(func() *authority {
	a := &authority{key: newKey()}
	a.cert = a.issue(&a.key.PublicKey, true)
	return a
})

func testAttestor(t *testing.T) *Attestor {
	a, err := newAttestor(testApp, "development", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: testRoot().cert.Raw}))
	if err != nil {
		t.Fatal(err)
	}
	return a
}

// fakePhone makes the proofs an iPhone's App Attest service would make.
type fakePhone struct {
	t       *testing.T
	root    *authority
	key     *ecdsa.PrivateKey
	keyID   []byte
	appID   string
	aaguid  string
	counter uint32
}

func newFakePhone(t *testing.T) *fakePhone {
	key := newKey()
	point, _ := key.PublicKey.Bytes()
	return &fakePhone{t, testRoot(), key, digest(point), testApp, environments["development"], 0}
}

func cborHead(major byte, n int) []byte {
	return binary.BigEndian.AppendUint16([]byte{major<<5 | 25}, uint16(n))
}
func cborBytes(b []byte) []byte { return append(cborHead(2, len(b)), b...) }
func cborText(s string) []byte  { return append(cborHead(3, len(s)), s...) }

func join(parts ...[]byte) (all []byte) {
	for _, p := range parts {
		all = append(all, p...)
	}
	return all
}

func (p *fakePhone) authData(counter uint32) []byte {
	app := sha256.Sum256([]byte(p.appID))
	return binary.BigEndian.AppendUint32(append(app[:], 0x40), counter)
}

func (p *fakePhone) attest(clientDataHash []byte) []byte {
	auth := join(p.authData(0), []byte(p.aaguid), []byte{0, 32}, p.keyID)
	value, _ := asn1.Marshal(struct {
		Nonce []byte `asn1:"tag:1,explicit"`
	}{digest(join(auth, clientDataHash))})
	middle := &authority{key: newKey()}
	middle.cert = p.root.issue(&middle.key.PublicKey, true)
	leaf := middle.issue(&p.key.PublicKey, false, pkix.Extension{Id: nonceOID, Value: value})
	return join(cborHead(5, 3), cborText("fmt"), cborText("apple-appattest"),
		cborText("attStmt"), cborHead(5, 2), cborText("x5c"), cborHead(4, 2), cborBytes(leaf.Raw), cborBytes(middle.cert.Raw),
		cborText("receipt"), cborBytes(nil), cborText("authData"), cborBytes(auth))
}

func (p *fakePhone) assert(clientDataHash []byte) []byte {
	p.counter++
	auth := p.authData(p.counter)
	signature, _ := ecdsa.SignASN1(rand.Reader, p.key, digest(digest(join(auth, clientDataHash))))
	return join(cborHead(5, 2), cborText("signature"), cborBytes(signature), cborText("authenticatorData"), cborBytes(auth))
}

// Apple's published example, checked against Apple's real root certificate.
func TestAppleExample(t *testing.T) {
	encoded, err := os.ReadFile("testdata/apple_attestation_example.b64")
	if err != nil {
		t.Fatal(err)
	}
	object, _ := base64.StdEncoding.DecodeString(string(encoded))
	keyID, _ := base64.StdEncoding.DecodeString("zgSY9YSD+7TaDXssY6WlOPVS1K3Lmk+pFhlcSWE+ZV0=")
	// The example passed the challenge itself where apps pass its hash.
	challenge := []byte("example_server_challenge")
	check := func(app, environment string, when time.Time, challenge []byte) error {
		a, err := newAttestor(app, environment, appleRoot)
		if err != nil {
			t.Fatal(err)
		}
		a.now = func() time.Time { return when }
		_, err = a.attest(object, keyID, challenge)
		return err
	}
	const app = "1234567890.com.example.myapp"
	when := time.Date(2026, 4, 21, 12, 0, 0, 0, time.UTC)
	if err := check(app, "production", when, challenge); err != nil {
		t.Fatal(err)
	}
	for name, err := range map[string]error{
		"other app":         check("1234567890.com.example.other", "production", when, challenge),
		"other environment": check(app, "development", when, challenge),
		"expired":           check(app, "production", when.AddDate(1, 0, 0), challenge),
		"other challenge":   check(app, "production", when, []byte("x")),
	} {
		if !errors.Is(err, errAttest) {
			t.Errorf("%s: got %v", name, err)
		}
	}
}

func TestAttestRefusals(t *testing.T) {
	a, data := testAttestor(t), digest([]byte("data"))
	good := newFakePhone(t)
	object := good.attest(data)
	if _, err := a.attest(object, good.keyID, data); err != nil {
		t.Fatal(err)
	}
	forged := newFakePhone(t)
	forged.root = &authority{key: newKey()}
	forged.root.cert = forged.root.issue(&forged.root.key.PublicKey, true)
	if _, err := a.attest(forged.attest(data), forged.keyID, data); !errors.Is(err, errAttest) {
		t.Errorf("certificate from another root: %v", err)
	}
	other := newFakePhone(t)
	if _, err := a.attest(object, other.keyID, data); !errors.Is(err, errAttest) {
		t.Errorf("another key ID: %v", err)
	}
	for i := range object {
		a.attest(object[:i], good.keyID, data) // must not panic
	}
}

func FuzzCBOR(f *testing.F) {
	f.Add([]byte{0xa1, 0x61, 'a', 0x82, 1, 0x41, 2})
	f.Add([]byte{0x9b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff})
	f.Fuzz(func(t *testing.T, data []byte) { decodeCBOR(data) })
}

func TestChallenges(t *testing.T) {
	c, now := newChallenger(), time.Now()
	one := c.issue(now)
	if !c.valid(one, now) || c.valid(one, now.Add(challengeLifetime+2*time.Second)) || newChallenger().valid(one, now) {
		t.Fatal("challenge validity is wrong")
	}
}

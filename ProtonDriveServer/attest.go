package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	_ "embed"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"time"
)

// Apple's App Attestation Root CA, from
// https://www.apple.com/certificateauthority/Apple_App_Attestation_Root_CA.pem
//
//go:embed apple_app_attest_root.pem
var appleRoot []byte

var (
	errAttest    = errors.New("the App Attest proof isn't valid")
	nonceOID     = asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 8, 2}
	environments = map[string]string{
		"development": "appattestdevelop",
		"production":  "appattest\x00\x00\x00\x00\x00\x00\x00",
	}
)

// Attestor checks App Attest proofs for one app, following Apple's
// "Validating apps that connect to your server".
type Attestor struct {
	appIDHash [32]byte
	aaguid    string
	roots     *x509.CertPool
	now       func() time.Time
}

func newAttestor(appID, environment string, rootPEM []byte) (*Attestor, error) {
	aaguid, ok := environments[environment]
	if !ok {
		return nil, errors.New("the App Attest environment must be development or production")
	}
	roots := x509.NewCertPool()
	if appID == "" || !roots.AppendCertsFromPEM(rootPEM) {
		return nil, errors.New("App Attest needs an app ID and Apple's root certificate")
	}
	return &Attestor{sha256.Sum256([]byte(appID)), aaguid, roots, time.Now}, nil
}

func refused(why string) error { return fmt.Errorf("%w: %s", errAttest, why) }

// attest verifies a new key and returns its public key as an X9.62 point.
func (a *Attestor) attest(object, keyID, clientDataHash []byte) ([]byte, error) {
	value, rest, err := decodeCBOR(object)
	top, _ := value.(map[string]any)
	if err != nil || len(rest) != 0 || top["fmt"] != "apple-appattest" {
		return nil, refused("unreadable attestation")
	}
	statement, _ := top["attStmt"].(map[string]any)
	chain, _ := statement["x5c"].([]any)
	authData, _ := top["authData"].([]byte)
	if len(chain) < 2 || len(chain) > 4 {
		return nil, refused("missing certificates")
	}
	var certs []*x509.Certificate
	for _, raw := range chain {
		der, _ := raw.([]byte)
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return nil, refused("unreadable certificate")
		}
		certs = append(certs, cert)
	}
	intermediates := x509.NewCertPool()
	for _, c := range certs[1:] {
		intermediates.AddCert(c)
	}
	leaf := certs[0]
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: a.roots, Intermediates: intermediates,
		CurrentTime: a.now(), KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageAny}}); err != nil {
		return nil, refused("certificates don't lead to Apple")
	}

	nonce := sha256.Sum256(append(bytes.Clone(authData), clientDataHash...))
	if !bytes.Equal(certificateNonce(leaf), nonce[:]) {
		return nil, refused("made for a different request")
	}
	key, ok := leaf.PublicKey.(*ecdsa.PublicKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, refused("unexpected key type")
	}
	point, err := key.Bytes()
	if err != nil {
		return nil, refused("unexpected key type")
	}
	if digest := sha256.Sum256(point); !bytes.Equal(digest[:], keyID) {
		return nil, refused("key ID doesn't match")
	}

	// RP ID hash (32), flags (1), counter (4), aaguid (16), ID length (2), ID (32)
	if len(authData) < 87 {
		return nil, refused("short authenticator data")
	}
	if !bytes.Equal(authData[:32], a.appIDHash[:]) {
		return nil, refused("from a different app")
	}
	if binary.BigEndian.Uint32(authData[33:37]) != 0 {
		return nil, refused("key was already used")
	}
	if string(authData[37:53]) != a.aaguid {
		return nil, refused("from the other App Attest environment")
	}
	if binary.BigEndian.Uint16(authData[53:55]) != 32 || !bytes.Equal(authData[55:87], keyID) {
		return nil, refused("credential ID doesn't match")
	}
	return point, nil
}

func certificateNonce(cert *x509.Certificate) []byte {
	for _, ext := range cert.Extensions {
		if !ext.Id.Equal(nonceOID) {
			continue
		}
		var wrapper struct {
			Nonce []byte `asn1:"tag:1,explicit"`
		}
		if rest, err := asn1.Unmarshal(ext.Value, &wrapper); err == nil && len(rest) == 0 {
			return wrapper.Nonce
		}
	}
	return nil
}

// assert verifies a signature from a paired key and returns its new counter.
func (a *Attestor) assert(object, point, clientDataHash []byte, lastCounter uint32) (uint32, error) {
	value, rest, err := decodeCBOR(object)
	top, _ := value.(map[string]any)
	signature, _ := top["signature"].([]byte)
	authData, _ := top["authenticatorData"].([]byte)
	if err != nil || len(rest) != 0 || len(authData) < 37 {
		return 0, refused("unreadable assertion")
	}
	key, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), point)
	if err != nil {
		return 0, refused("unreadable stored key")
	}
	nonce := sha256.Sum256(append(bytes.Clone(authData), clientDataHash...))
	digest := sha256.Sum256(nonce[:])
	if !ecdsa.VerifyASN1(key, digest[:], signature) {
		return 0, refused("wrong signature")
	}
	if !bytes.Equal(authData[:32], a.appIDHash[:]) {
		return 0, refused("from a different app")
	}
	counter := binary.BigEndian.Uint32(authData[33:37])
	if counter <= lastCounter {
		return 0, refused("already used")
	}
	return counter, nil
}

// Challenges are signed rather than stored, so a flood of requests from the
// internet can't fill memory or push out a real one. Replays fail anyway: a
// pairing code works once and an assertion's counter must increase.
type Challenger struct{ secret [32]byte }

const challengeLifetime = 2 * time.Minute

func newChallenger() *Challenger {
	c := &Challenger{}
	rand.Read(c.secret[:])
	return c
}

func (c *Challenger) sign(body []byte) []byte {
	mac := hmac.New(sha256.New, c.secret[:])
	mac.Write(body)
	return mac.Sum(nil)
}

func (c *Challenger) issue(now time.Time) string {
	body := make([]byte, 24)
	rand.Read(body[:16])
	binary.BigEndian.PutUint64(body[16:], uint64(now.Add(challengeLifetime).Unix()))
	return base64.RawURLEncoding.EncodeToString(append(body, c.sign(body)...))
}

func (c *Challenger) valid(challenge string, now time.Time) bool {
	raw, err := base64.RawURLEncoding.DecodeString(challenge)
	return err == nil && len(raw) == 56 && hmac.Equal(raw[24:], c.sign(raw[:24])) &&
		now.Unix() <= int64(binary.BigEndian.Uint64(raw[16:24]))
}

// The app signs these exact texts, so a proof for one purpose can't serve another.
func pairingData(challenge, code string) []byte {
	return []byte("sakura-drive pair v1\n" + challenge + "\n" + code)
}

func sessionData(challenge string) []byte {
	return []byte("sakura-drive session v1\n" + challenge)
}

func unpairData(challenge string) []byte {
	return []byte("sakura-drive unpair v1\n" + challenge)
}

func digest(data []byte) []byte {
	sum := sha256.Sum256(data)
	return sum[:]
}

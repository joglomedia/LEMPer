package auth

import (
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base32"
	"encoding/base64"
	"encoding/binary"
	"time"
	"unicode/utf8"
)

const (
	minPasswordRunes   = 12
	maxPasswordBytes   = 1024
	passwordSaltBytes  = 16
	passwordIterations = 600_000
	tokenBytes         = 32
	totpSecretBytes    = 20
	totpPeriod         = 30
)

var (
	tokenEncoding = base64.RawURLEncoding.Strict()
	totpEncoding  = base32.StdEncoding.WithPadding(base32.NoPadding)
	// Share the work limit across open stores in the process and reject excess
	// requests immediately so expensive work never needs an unbounded queue.
	passwordSlots = make(chan struct{}, 2)
)

func startPasswordWork() bool {
	select {
	case passwordSlots <- struct{}{}:
		return true
	default:
		return false
	}
}

func finishPasswordWork() { <-passwordSlots }

func validNewPassword(password string) bool {
	return len(password) <= maxPasswordBytes && utf8.ValidString(password) && utf8.RuneCountInString(password) >= minPasswordRunes
}

func secretEqual(a, b []byte) bool {
	return subtle.ConstantTimeCompare(a, b) == 1
}

func derivePassword(password string, salt []byte) ([]byte, error) {
	hash, err := pbkdf2.Key(sha256.New, password, salt, passwordIterations, sha256.Size)
	if err != nil {
		return nil, errStore
	}
	return hash, nil
}

func newPasswordHash(password string) (salt, hash []byte, err error) {
	salt = make([]byte, passwordSaltBytes)
	rand.Read(salt)
	hash, err = derivePassword(password, salt)
	return salt, hash, err
}

func (c credential) checkPassword(password string) error {
	if len(c.salt) != passwordSaltBytes || len(c.passwordHash) != sha256.Size {
		return errStore
	}
	hash, err := derivePassword(password, c.salt)
	if err != nil {
		return err
	}
	if !secretEqual(hash, c.passwordHash) {
		return errDenied
	}
	return nil
}

func newToken() (string, []byte) {
	var raw [tokenBytes]byte
	rand.Read(raw[:])
	digest := sha256.Sum256(raw[:])
	return tokenEncoding.EncodeToString(raw[:]), digest[:]
}

func tokenDigest(token string) []byte {
	if len(token) != tokenEncoding.EncodedLen(tokenBytes) {
		return nil
	}
	raw, err := tokenEncoding.DecodeString(token)
	if err != nil || len(raw) != tokenBytes {
		return nil
	}
	digest := sha256.Sum256(raw)
	return digest[:]
}

func newTOTPSecret() []byte {
	secret := make([]byte, totpSecretBytes)
	rand.Read(secret)
	return secret
}

// totp implements the RFC 6238 SHA-1 profile with six decimal digits.
func totp(secret []byte, step int64) [6]byte {
	var counter [8]byte
	binary.BigEndian.PutUint64(counter[:], uint64(step))
	mac := hmac.New(sha1.New, secret)
	mac.Write(counter[:])
	sum := mac.Sum(nil)
	offset := sum[len(sum)-1] & 0x0f
	value := (binary.BigEndian.Uint32(sum[offset:]) & 0x7fff_ffff) % 1_000_000
	var code [6]byte
	for i := len(code) - 1; i >= 0; i-- {
		code[i] = byte(value%10) + '0'
		value /= 10
	}
	return code
}

func (s *Store) matchOTP(c credential, otp string, now time.Time) (int64, bool) {
	if s.role == "tenant" {
		return -1, true
	}
	if len(otp) != 6 || len(c.totpSecret) != totpSecretBytes {
		return -1, false
	}
	current := now.Unix() / totpPeriod
	previousMatch := false
	match := int64(-1)
	for step := current - 1; step <= current+1; step++ {
		if step < 0 {
			continue
		}
		code := totp(c.totpSecret, step)
		if secretEqual(code[:], []byte(otp)) {
			if step <= c.totpStep {
				previousMatch = true
			}
			match = step
		}
	}
	// Reject a consumed step even if a neighboring step happens to produce
	// the same six digits.
	return match, match >= 0 && !previousMatch
}

func (s *Store) validStep(step int64, now time.Time) bool {
	current := now.Unix() / totpPeriod
	return s.role == "tenant" || (step >= current-1 && step <= current+1)
}

package auth

import "testing"

func TestPasswordRoundTrip(t *testing.T) {
	const password = "correct horse battery staple"
	hash, err := HashPassword(password)
	if err != nil {
		t.Fatal(err)
	}
	if !VerifyPassword(hash, password) {
		t.Fatal("the password did not verify")
	}
	if VerifyPassword(hash, "wrong password") {
		t.Fatal("a wrong password verified")
	}
	other, err := HashPassword(password)
	if err != nil {
		t.Fatal(err)
	}
	if other == hash {
		t.Fatal("two hashes with fresh salts were identical")
	}
}

func TestTokenHashIsStable(t *testing.T) {
	raw, hash, err := NewToken()
	if err != nil {
		t.Fatal(err)
	}
	if raw == "" || len(hash) != 32 {
		t.Fatalf("unexpected token (%q, %d bytes)", raw, len(hash))
	}
	if string(TokenHash(raw)) != string(hash) {
		t.Fatal("the stored hash is not SHA-256 of the token")
	}
}

func TestUsernameRules(t *testing.T) {
	for _, name := range []string{"abc", "Player_1", "nice.dot-name", "ABCDEFGHIJ0123456789"} {
		if !ValidUsername(name) {
			t.Errorf("%q should be valid", name)
		}
	}
	for _, name := range []string{"ab", "with space", "semi;colon", "this-name-is-far-too-long"} {
		if ValidUsername(name) {
			t.Errorf("%q should be invalid", name)
		}
	}
}

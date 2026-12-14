package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestAVPasskeyProviderIsolatesRelyingParty(t *testing.T) {
	const signIn = "/passkeys/authentication/options"
	const registration = "/passkeys/registration/options"
	primary := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `{"options":{"rpId":"vstupenky.online"}}`)
	}))
	defer primary.Close()
	av := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case signIn:
			fmt.Fprint(w, `{"options":{"rpId":"app.absolventskyvelehrad.cz"}}`)
		case registration:
			fmt.Fprint(w, `{"options":{"rp":{"id":"app.absolventskyvelehrad.cz"}}}`)
		default:
			t.Errorf("unexpected AV endpoint: %s", r.URL.Path)
		}
	}))
	defer av.Close()

	store := &channelStore{providerAuth: primary.URL, avPasskeyAuth: av.URL, client: av.Client()}
	request := httptest.NewRequest(http.MethodPost, "/", nil)
	for _, test := range []struct {
		name         string
		organization int64
		origin, path string
		status       int
	}{
		{"tickets remains on primary", 3, "https://vstupenky.online", signIn, http.StatusOK},
		{"AV web and native channel use AV RP", 8, "https://app.absolventskyvelehrad.cz", signIn, http.StatusOK},
		{"AV registration uses AV RP", 8, "https://app.absolventskyvelehrad.cz", registration, http.StatusOK},
		{"AV mail uses AV RP", 8, "https://mail.absolventskyvelehrad.cz", signIn, http.StatusOK},
		{"tickets cannot use an AV origin", 3, "https://app.absolventskyvelehrad.cz", signIn, 0},
		{"AV cannot use the shared RP after cutover", 8, "https://vstupenky.online", signIn, 0},
		{"similar origin does not inherit AV RP", 8, "https://app.absolventskyvelehrad.cz.example", signIn, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			status, body := store.passkeyProviderPOST(request, test.organization, test.origin, test.path, nil)
			if status != test.status {
				t.Fatalf("got status %d, want %d", status, test.status)
			}
			if test.organization == 3 && status == http.StatusOK &&
				string(body) != `{"options":{"rpId":"vstupenky.online"}}` {
				t.Fatal("tickets did not receive primary provider options")
			}
		})
	}
	store.avPasskeyAuth = primary.URL
	if status, _ := store.passkeyProviderPOST(request, 8, "https://app.absolventskyvelehrad.cz", signIn, nil); status != 0 {
		t.Fatal("incorrect RP from the AV provider must be rejected")
	}
}

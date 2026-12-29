package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestPasskeyProviderBindsRelyingParty(t *testing.T) {
	const signIn = "/passkeys/authentication/options"
	const registration = "/passkeys/registration/options"
	const brokerToken = "fixture-broker-token"

	for _, test := range []struct {
		name         string
		organization int64
		origin, path string
		rp, replyRP  string
		status       int
	}{
		{"Tickets uses the primary RP", 3, "https://vstupenky.online", signIn, primaryPasskeyRP, primaryPasskeyRP, http.StatusOK},
		{"Hvezda uses the primary RP", 7, "https://hvezdamorska.festapp.net", signIn, primaryPasskeyRP, primaryPasskeyRP, http.StatusOK},
		{"AV web and native use the AV RP", 8, "https://app.absolventskyvelehrad.cz", signIn, avPasskeyRP, avPasskeyRP, http.StatusOK},
		{"AV registration uses the AV RP", 8, "https://app.absolventskyvelehrad.cz", registration, avPasskeyRP, avPasskeyRP, http.StatusOK},
		{"AV Webmail uses the AV RP", 8, "https://mail.absolventskyvelehrad.cz", signIn, avPasskeyRP, avPasskeyRP, http.StatusOK},
		{"Tickets cannot use an AV origin", 3, "https://app.absolventskyvelehrad.cz", signIn, "", "", 0},
		{"AV cannot use the shared RP", 8, "https://vstupenky.online", signIn, "", "", 0},
		{"Similar origin does not inherit the AV RP", 8, "https://app.absolventskyvelehrad.cz.example", signIn, "", "", 0},
		{"Incorrect RP from GoTrue is rejected", 8, "https://app.absolventskyvelehrad.cz", signIn, avPasskeyRP, primaryPasskeyRP, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if test.rp == "" || r.Header.Get("X-Festapp-Passkey-Rp") != test.rp ||
					r.Header.Get("X-Festapp-Passkey-Token") != brokerToken || r.URL.Path != test.path {
					t.Errorf("GoTrue received the wrong broker context for %s", r.URL.Path)
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"options": map[string]any{
					"rpId": test.replyRP,
					"rp":   map[string]string{"id": test.replyRP},
				}})
			}))
			defer provider.Close()

			store := &channelStore{providerAuth: provider.URL, passkeyBrokerToken: brokerToken, client: provider.Client()}
			request := httptest.NewRequest(http.MethodPost, "/", nil)
			request.Header.Set("X-Festapp-Passkey-Rp", "untrusted.example")
			status, _ := store.passkeyProviderPOST(request, test.organization, test.origin, test.path, nil)
			if status != test.status {
				t.Fatalf("got status %d, want %d", status, test.status)
			}
		})
	}
}

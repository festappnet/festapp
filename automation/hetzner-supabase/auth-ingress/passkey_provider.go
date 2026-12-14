package main

import (
	"encoding/json"
	"net/http"
	"strings"
)

const avPasskeyOrganization int64 = 8
const avPasskeyRP = "app.absolventskyvelehrad.cz"

func (store *channelStore) avPasskeyOrigin(origin string) bool {
	return store.avPasskeyAuth != "" &&
		(origin == "https://"+avPasskeyRP || origin == "https://mail.absolventskyvelehrad.cz")
}

// Callers have already checked the channel policy or the registration receipt.
// The alternate upstream is only used for AV passkey operations.
func (store *channelStore) passkeyProviderPOST(r *http.Request, organization int64, origin, path string, payload any) (int, []byte) {
	if store.avPasskeyAuth == "" {
		return store.providerPOST(r, path, payload)
	}
	isAVOrganization := organization == avPasskeyOrganization
	if isAVOrganization != store.avPasskeyOrigin(origin) {
		return 0, nil
	}
	if !isAVOrganization {
		return store.providerPOST(r, path, payload)
	}
	status, body := store.providerRequestAt(r, store.avPasskeyAuth, http.MethodPost, path, payload)
	if status != http.StatusOK || !strings.HasSuffix(path, "/options") {
		return status, body
	}
	var response struct {
		Options struct {
			AuthenticationRP string `json:"rpId"`
			RegistrationRP   struct {
				ID string `json:"id"`
			} `json:"rp"`
		} `json:"options"`
	}
	if json.Unmarshal(body, &response) != nil {
		return 0, nil
	}
	if path == "/passkeys/registration/options" {
		if response.Options.RegistrationRP.ID != avPasskeyRP {
			return 0, nil
		}
	} else if response.Options.AuthenticationRP != avPasskeyRP {
		return 0, nil
	}
	return status, body
}

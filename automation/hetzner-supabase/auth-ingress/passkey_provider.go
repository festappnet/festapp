package main

import (
	"encoding/json"
	"net/http"
	"strings"
)

const avPasskeyOrganization int64 = 8
const avPasskeyRP = "app.absolventskyvelehrad.cz"
const primaryPasskeyRP = "vstupenky.online"

// Callers have already checked the channel policy or the registration receipt.
func (store *channelStore) passkeyProviderPOST(r *http.Request, organization int64, origin, path string, payload any) (int, []byte) {
	if store.passkeyBrokerToken == "" {
		return store.providerPOST(r, path, payload)
	}
	isAVOrganization := organization == avPasskeyOrganization
	isAVOrigin := origin == "https://"+avPasskeyRP || origin == "https://mail.absolventskyvelehrad.cz"
	if isAVOrganization != isAVOrigin {
		return 0, nil
	}

	expectedRP := primaryPasskeyRP
	if isAVOrganization {
		expectedRP = avPasskeyRP
	}
	status, body := store.providerRequestWithRP(r, http.MethodPost, path, payload, expectedRP)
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
		if response.Options.RegistrationRP.ID != expectedRP {
			return 0, nil
		}
	} else if response.Options.AuthenticationRP != expectedRP {
		return 0, nil
	}
	return status, body
}

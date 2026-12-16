# Povinný přístupový klíč - výsledek izolovaného ověření

Implementace vznikla na `f3f83506a` a pro začlenění do `main` byla přenesena na `ab94638d5`, který zahrnuje novou migraci i samostatné nastavení vzhledu webmailu. Migrace `20261216110000_assigned_passkey_requirements.sql` zavádí auditované přiřazení podle organizace a UUID účtu. Hranice se vyhodnocuje z `auth.sessions.created_at` při stávající kontrole relace. Přidání prvního klíče vyžaduje čerstvé heslo a případné stávající MFA. Přístup otevře následné přihlášení klíčem. Obnova zneplatní relace a zachová organizační přiřazení.

## Ověření organizací

| Scénář | vstupenky.online (3) | Absolventský Velehrad (8) |
| --- | --- | --- |
| Nepřiřazený účet a relace před přiřazením | Bez nového ověření | Bez nového ověření |
| Nová relace, první registrace a následný přístup | Prošlo | Prošlo |
| Nová relace s již uloženým klíčem | Heslo samo blokováno, klíč otevřel přístup | Heslo samo blokováno, klíč otevřel přístup |
| Flutter web | Skutečné přihlášení přes kanál Flutter web. Registrace předána hlavnímu webu. | Skutečné přihlášení přes kanál Flutter web. Registrace v tomto kanálu dostupná. |
| Webmail | Mimo rozsah | Kanál nabízí přihlášení, první registraci předává hlavnímu webu. Před dokončením nenačítá schránky. |
| Nové propojení MCP a HTTP API | Samostatná Auth relace přes přístupový klíč | Samostatná Auth relace přes přístupový klíč |
| Síťový přírůstek kontrol při načtení / refreshi | 0 / 0 | 0 / 0 |

Hlavní webové průchody běžely v izolovaném Chromium s virtuálním WebAuthn autentizátorem a s připnutými verzemi GoTrue a PostgREST. Test používal přesné originy obou aplikací, zachycené lokálně. Pro Flutter prošel kanál v reálném Auth a dva klientské případy obnovení omezené relace v kanonickém kroku. Test webmailu ověřil přiřazenou organizaci, správný odkaz a zákaz přístupu ke schránce při čekání na první klíč. Skutečné produkční RP, fyzické zařízení a synchronizace klíče mezi zařízeními zůstávají předmětem ověření při budoucím zavádění.

Při načtení použil web svůj jeden stávající dotaz na stav relace. Při refreshi nepřibyl žádný dotaz na tento stav. Databáze načítá případné přiřazení podle primárního klíče ve stávajícím dotazu na relaci. Lokální měření latence jednotlivých volání podléhalo kolísání. Nevypovídá o latenci v produkci.

## Kontroly

- `seat-mcp-contracts-2` prošel se 142 případy. Zahrnuje serverové blokování čtení i zápisu, časovou hranici, audit a idempotenci, nový i starý důkaz, souběh prvních registrací, obnovu a provázání účtu a organizace včetně sdíleného RP. Pro obě organizace vydal nový broker samostatnou relaci pro propojení bez použití OTP nebo tokenu relace otevřené v prohlížeči.
- `mcp-auth-contract`, `mcp-edge-policy` a `mcp-web-contract` prošly. Oba transporty za stejných podmínek vracejí `MFA_REQUIRED` před provedením operace. Dodatečný test obou REST endpointů ověřil vazbu souhlasu na zdrojovou relaci, zrušení rezervace a opakování po odmítnuté delegaci. Webový test ověřil uvolnění rezervace při opuštění stránky.
- `client-authentication` prošel s 13 případy podle inventáře. Prošel `web-startup`, `webmail-contract` a izolované desktopové a mobilní scénáře webmailu včetně kontroly předání na web. Prošly cílené kontroly Go, Google a QR, kontrola migrace a `python3 automation/ci/run.py inventory`.
- Cílená analýza Dart bez chyb. Pět stávajících diagnostik ve stylech a přetypováních zůstává v dotčených souborech.

Rozsah je místní implementace a ověření. Produkční migrace, konfigurace RP, nasazení, změny skutečných účtů a publikace větve podléhají samostatnému pokynu.

# Ověření Newsletterů od konceptu po doručení

## Scénáře v CI

| Scénář | Kde se ověřuje |
| --- | --- |
| Správce otevře Newslettery z Pošty nebo přímo. Běžný uživatel a nepovolený pořadatel se do nich nedostanou. Samostatný Mail pro vstupenky.online otevře newsletterové rozhraní přímo. | `webmail-browser-desktop` ověřuje navigaci a viditelnost. SQL ověřuje skutečná oprávnění. |
| Výběr obou šablon, nahrání obrázku do úložiště pořadatele, úprava HTML a vizuálního editoru, náhled na mobilu, uložení a nové načtení konceptu. Zpět, vpřed, zahození změn a smazání uloženého konceptu. | `webmail-browser-desktop` s řízenými odpověďmi API a obrazové služby. |
| Import CSV vyžaduje potvrzení souhlasu. Úprava jména a export zachovají jeho původ. Správce může přepnout na odběratele z formuláře a odhlásit externího odběratele v potvrzovacím modálu. | Prohlížeč pro uživatelský průchod. SQL pro atomický import, deduplikaci a respektování odhlášení. |
| Testovací zpráva ponechá kampaň v konceptu. Po vyčerpání limitu je tlačítko nedostupné. Správce může dostupnost znovu načíst. | Prohlížeč pro zobrazení stavů. SQL pro skutečný klouzavý limit testovacích zpráv. |
| Kontrola příjemců, zákaz potvrzení prázdného výběru a opakování požadavku se stejným ID po ztrátě odpovědi. | Prohlížeč pro výběr a opakování požadavku. SQL a `seat-delivery` pro jediné schválení seznamu bez dvojího zařazení. |
| Při denní kapacitě jedna zpráva odejde první příjemce a po uvolnění kapacity druhý. Vyřazený příjemce se do fronty nedostane. Historie odliší doručení od vrácené zprávy. | `seat-delivery` používá skutečnou databázi, frontu, renderer a serializaci požadavku SES. Lokální adaptér zaznamená příjemce, HTML, prostý text a hlavičky pro odhlášení. |
| Zastavení kampaně a odhlášení zablokují čekající zprávu. Správce může otevřít jednotlivý pokus o doručení, cizí organizace přehled nedostane. | Prohlížeč pro potvrzení a historii. SQL pro ochranu čekajících zpráv a dat jiné organizace. |

## Souvislý průchod v `webmail-browser-stack`

Playwright otevře Festapp Mail nad jednou jednorázovou databází se skutečnými
službami GoTrue, PostgREST a Newsletter Edge. Test se přihlásí postupně jako
editor bez práv k newsletterům, správce jiné organizace a správce pořadatele.
Správce importuje CSV, uloží a znovu otevře koncept s bannerem a potvrdí dva
příjemce při denní kapacitě jedna zpráva. Stejné potvrzení lze bezpečně zopakovat.
Test posune okno kapacity v databázi, zapíše doručení i vrácení a obě události
ověří v historii otevřené znovu přes seznam kampaní. V další kampani provede
jednoklikové odhlášení z odkazu skutečně vytvořeného rendererem a zastaví
zbývající rozesílku přes její modál. Po zastavení ověří prázdnou frontu.

Lokální obrazový adaptér ukládá bajty banneru a autorizovaný záznam obrázku
přes skutečné RPC. Lokální poštovní adaptér zachycuje požadavky připravené pro
SES a vrací syntetické výsledky. Testovací proces ukládá tyto výsledky přes
frontu. Žádný požadavek na odeslání nejde k externímu poskytovateli.

## Lokální spuštění

```sh
pnpm --dir apps/webmail run build
node web_client/scripts/test_festapp_webmail.mjs desktop-and-origins
node web_client/scripts/run_db_tests.js database/tests/organization_verification/public_projection_test.sql
python3 automation/local_db/runtime.py exec -- node automation/email-delivery/rehearse-newsletter.mjs
```

Po sestavení Mailu lze spustit souvislý běh stejným příkazem jako v CI.
Vyžaduje Docker, Deno, pnpm a Chromium nainstalované pro Playwright.

```sh
python3 automation/local_db/runtime.py exec -- python3 automation/ci/run.py step webmail-browser-stack
```

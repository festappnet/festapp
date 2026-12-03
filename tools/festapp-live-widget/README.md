# Festapp Live pro macOS

Festapp Live je přesouvatelný panel značky vstupenky.online. Ukazuje počet přihlášek nebo objednaných vstupenek podle nastavení vybrané akce a obsazenost formuláře. Při nové přihlášce nebo vstupence panel krátce zobrazí konfety. Jména můžete skrýt, zkrátit na křestní jméno nebo iniciály a případně zobrazit celé. Widget zobrazí jméno pouze tehdy, když ho zná pro konkrétního účastníka nebo držitele vstupenky. V nastavení můžete zapnout oslavu přes celou obrazovku a zvolit jeden extra produkt. Pokud produkt patří k nové přihlášce nebo vstupence, jeho konkrétní název se odhalí ve druhé oslavě. Platí to i pro bezplatné produkty. Jména se zobrazují pouze při zapnuté volbě v nastavení. V ukázkové akci můžete hned kliknout na **Přidat účastníka**.

## Připojení účtu

1. V nastavení widgetu klikněte na **Propojit na webu**.
2. Na vstupenky.online vyberte akce a potvrďte oprávnění ke čtení účastníků, formulářů a výběrů produktů.
3. Vraťte se do widgetu a vyberte akci. Widget ověřuje stav přes chráněné Festapp API přibližně po 15 sekundách.
4. Přístup najdete pod názvem **Festapp Live** ve [Správě přístupů](https://vstupenky.online/settings/connections). Odtud jej můžete kdykoli odebrat.

V nastavení akce vyberte formulář pro zobrazení kapacity a případně nastavte nižší cíl widgetu. Cíl se projeví jen na Macu. Ukazatel kapacity můžete úplně skrýt. Údaj o volných místech je ve výchozím stavu skrytý a lze jej zapnout zvlášť. Widget ukládá obnovovací token a vybranou akci do macOS Klíčenky. Při výpadku zobrazuje stav posledního úspěšného načtení. Vyžaduje macOS 14 nebo novější. Sestavení na tomto Macu vytváří aplikaci pro Apple Silicon.

## Registrace klienta

Na regionálním issueru `https://mcp.vstupenky.online` patří [registrace aplikace](issuer-client.json) do `clients` v chráněné konfiguraci. Přidává klienta s operacemi `access.inspect`, `profiles.list`, `forms.list` a `orders.registrationProducts`. Native redirect má dynamický port na `127.0.0.1`. Žádný klientský secret se nedistribuuje. Stávající souhlas a správa přístupu patří webu vstupenky.online.

Po autorizované aktualizaci konfigurace ověřte, že issuer klienta rozeznává, v prohlížeči nabízí výběr akce a po schválení zobrazí jeho záznam ve správě přístupů. Po odebrání přístupu musí další čtení selhat. Widget používá vlastní klientské ID `festapp-live-widget`.

## Sestavení a kontrola

```sh
swift test --package-path tools/festapp-live-widget
pnpm --dir tools/festapp exec node --test --test-name-pattern 'Festapp Live' test/remote.test.mjs
tools/festapp-live-widget/build-app.sh "$HOME/Applications/Festapp Live.app"
open "$HOME/Applications/Festapp Live.app"
```

Pro kontrolu nativního okna, návratu z prohlížeče, Klíčenky a ukázkových snímků spusťte:

```sh
"$HOME/Applications/Festapp Live.app/Contents/MacOS/FestappLive" --smoke-test "$(mktemp -d)"
```

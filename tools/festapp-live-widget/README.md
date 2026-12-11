# Festapp Live pro macOS

Festapp Live je přesouvatelný panel značky vstupenky.online. Ukazuje počet přihlášek nebo objednaných vstupenek podle nastavení vybrané akce a obsazenost formuláře. Při nové přihlášce nebo vstupence panel krátce zobrazí konfety. Jména můžete skrýt, zkrátit na křestní jméno nebo iniciály a případně zobrazit celé. Widget zobrazí jméno pouze tehdy, když ho zná pro konkrétního účastníka nebo držitele vstupenky. V nastavení můžete zapnout oslavu přes celou obrazovku a zvolit jeden extra produkt. Po názvu události se zobrazí samotný název vybraného produktu. Každá nová přihláška nebo vstupenka má vlastní šestisekundovou oslavu. Přijdou-li současně, widget je zobrazí postupně. V nastavení celoobrazovkové oslavy můžete zapnout vlastní poznámku. Platí to i pro bezplatné produkty. Jména se zobrazují pouze při zapnuté volbě v nastavení. V ukázkové akci můžete hned kliknout na **Přidat účastníka**.

## Projektor a sdílení obrazovky

V **Nastavení → Oslavy** zapněte celoobrazovkovou oslavu a v nabídce **Obrazovka pro oslavy** vyberte projektor nebo monitor. Widget může zůstat na jiné obrazovce. Oslava ukáže pořadí účastníka nebo vstupenky podle aktuálního seznamu při příchodu. Tlačítkem **Vyzkoušet oslavu** ověříte, co diváci uvidí, bez registrace nebo změny počtu účastníků.

Při sdílení vyberte ve videohovoru celou stejnou obrazovku. Sdílení konkrétního okna zachytí jen obsah tohoto okna. Při zrcadlení macOS zobrazí stejný obraz na zrcadlených displejích. Když se vybraný displej odpojí, celoobrazovkové oslavy se pozastaví a po jeho opětovném připojení pokračují s dalšími přihlášeními.

Hlavní počítadlo zobrazuje jednu položku za aktivní přihlášku nebo jednu položku za aktivní vstupenku podle nastavení akce. Volba seznamu účastníků řídí pouze oslavy.

## Připojení k akci

1. Klikněte na **Propojit akci**. Widget otevře vstupenky.online v prohlížeči.
2. Pokud je to potřeba, přihlaste se účtem Festapp. Na webu vyberte jednu akci a potvrďte přístup pouze ke čtení.
3. Widget načte vybranou akci a obnoví ji po signálu změny. Pokud server čekání na změnu nepodporuje, widget kontroluje stav přibližně po 15 sekundách.
4. Přístup můžete odvolat tlačítkem **Odpojit** v nastavení widgetu nebo ve [Správě přístupů](https://vstupenky.online/settings/connections).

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

Po nasazení ochrany osobních údajů požádá widget odděleně o jména kupujících
a údaje účastníků. Když je pořadatel nepovolí, nové registrace a počty lze
sledovat bez zobrazování jmen. Před publikací nové verze widgetu ověřte, že
regionální issuer používá aktualizovanou registraci klienta.

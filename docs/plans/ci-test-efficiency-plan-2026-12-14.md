# Přesnější výběr a rychlejší testy Festapp CI

Datum 2026-12-14. Ověření standard. Astra 6.3 Medium posoudila návrh nad PR #1408 a výsledky GitHub Actions. Další změny vycházejí z ověřené revize `bb95cbc74` a při publikaci z aktuálního mainu.

## Rozsah a cíle

Omezit nevyžádané běhy a odstranit čekání nebo opakování, které nezvyšuje pokrytí. Zachovat všech 13 povinných jobů, nezávislé důkazy a testy oprávnění, skutečný browser a SQL upgrade. Nové či neznámé vstupy stále vyžadují plný konzervativní výběr. Reuse nikdy nenahrazuje běh po nejistém důkazu.

## Prováděcí vlny

1. **MCP.** Soubor `web_client/src/components/forms/waitlist_form.js` podle původní mapy zneplatní šest MCP jednotek. Zachovat konzervativní webový kontrakt a jeho přípravu. Zúžit backendové MCP jednotky na ověřené webové závislosti, včetně sdíleného vzhledu přihlašovací stránky a písem. Ověřit trasu passkey fixture ještě před zúžením, importy a pozitivní i negativní vzorky výběru. První Node příkaz `mcp-auth-contract` zvýšit na dva paralelní procesy. Lokální měření stejného příkazu s 308 případy bylo 28,6 s pro jeden proces a 15,4 s pro dva. Zachovat serializaci uvnitř jednotlivých testovacích souborů a u webhook příkazu. Rezervovat odpovídající paměť a potvrdit na GitHubu, že celý backend zrychlí i při souběhu.
2. **Čas v testech souhlasu.** Nahradit dlouhé pevné prodlevy ve fixtures pro Complianz, Cookiebot a CookieConsent řízeným krokem skutečně registrovaného pollu. Zachovat doručení zpráv, cleanup, hranice lease, situace bez události a jednotlivá očekávání. Nezkracovat produkční timeouty. Skutečné prohlížečové scénáře dál ověřují skutečný čas. Spustit celé dotčené soubory a porovnat počty, názvy i dobu běhu.
3. **Jedno vlastnictví stejných kontrol.** V jednotkách zrovnoprávnit výběr vstupů před odstraněním druhého identického volání embed testů a kontrol generovaných migrací. Autorizační, upgrade a databázové testy se spouštějí dál. U Apple Wallet má kontrola generátoru jednu jednotku a musí se vybrat i při úpravě jeho vstupů. Totéž platí pro trojici kontrol migrací measurement. Ověřit počet vlastníků a invazivní vstupy konkrétními testy selektoru.
4. **Flutter.** Jeden běh `ticket-client` pokryje dosavadní první tři skupiny bez filtrování. Běh s `--plain-name` zůstane samostatný. Zachovat jednu Flutter úlohu a `--concurrency=1`. Z porovnání původních GitHub JSONL a nových JSONL vynechat technické události, ověřit stejné identity a počet skutečně vykonaných případů přes kanonický inventář a změřit obě invokace.

## Přejímka

Před publikací spustit cílené Node scénáře a `python3 automation/ci/run.py inventory`, kontrakty `automation/ci` a validaci diffu. Před push ověřit aktuální main. GitHub musí potvrdit 13 povinných jobů na přesném zdroji. Většinu času u plných běhů mohou určovat zbývající Flutter scénáře a fronta, proto vykázat časy přímo měněných jednotek i celý běh. Merge používá stávající ochranu větve a vyžaduje recenzi nebo explicitní administrátorskou výjimku. Produkční vydání a tenant build vyžadují samostatný rozsah.

## Záznam provedení

Astra 6.3 Medium připravila pořadí prací a provedla řízené pollingové testy. Stejných 104 případů prošlo pod Node 22.23.4 za 15,838 s oproti 31,303 s. Kontrolní součet názvů a pořadí případů se shoduje. Webový measurement příkaz prošel se 743 případy a oddělené kontroly čtyř generátorů prošly samostatně.

MCP kontrakt provedl všech 308 případů hlavní sady i všech 30 případů navazující webhook sady. Pro soubor waitlistového UI je přímým vlastníkem z backendu pouze webový MCP kontrakt. Jeho instalační závislost se přidá při sestavení plánu. Hodnoty z importovaného sdíleného vzhledu přihlašovací stránky, tématu, písem a pnpm konfigurace dál mění odpovídající backendové důkazy. GoTrue browser fixture zůstává prováděný svým dosavadním vstupem.

Flutter provedl stejné identity a příznaky skip u všech 265 případů proti předchozímu hostovanému artefaktu. Záznamy obsahují dvě místo čtyř volání. První lokální mirror zaznamenal PASS u všech čtyř jednotek, ale odmítl celkové potvrzení, protože během běhu přibyla úprava samostatného kontraktního testu selektoru. Pro publikaci slouží neměnné lokální cílené výsledky a kontrola poslední revize v GitHub Actions. Prošlo 137 kontraktů CI a inventář 487 SQL případů.

Navazující větev je oddělená od PR #1408. GitHub spustí kanonické workflow proti mainu a samotné změny této vlny lze porovnat s větevním bodem `bb95cbc74`.

Kontrola Astra před měřením doplnila explicitní vlastnictví obou generovaných JS souborů a SQL šablony autorizační projekce. Kontrola Apple Wallet má také deklarovanou vlastní recepturu a sdílené vstupy sestavovače migrací. Selektor má pro tyto cesty samostatné pozitivní případy.

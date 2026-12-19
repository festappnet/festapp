# Povinné přístupové klíče a obnova účtu

Plán navazuje na [#1493](https://github.com/festappnet/festapp/issues/1493) a vychází z `main` na revizi `3d94eb72d`. [#1459](https://github.com/festappnet/festapp/pull/1459) už přidal auditované individuální přiřazení v organizaci a jeho vynucení u nových relací. Nové nastavení patří do sloupce **Přístupový klíč** v tabulce **Jednotka → Uživatelé**. Přiřazení patří ke členství uživatele v dané jednotce. Sloupec i postup obnovy se zpřístupní jen při povolené funkci `UNIT_PASSKEYS_ENABLED`. Výchozí stav je vypnuto. Vypnutí rozhraní samo neodstraňuje existující přiřazení. Stávající interní obnova umí zablokovat účet, odebrat relace a omezit registraci náhrady. U privilegovaných účtů vyžaduje dvě schválení. Nový požadavek přidává samoobslužný začátek obnovy s potvrzením e-mailu a jedním schválením.

## Rozdělení práce

### A. Sloupec Přístupový klíč v tabulce uživatelů jednotky

1. Přidat jediný úzký sloupec **Přístupový klíč** o šířce sloupce **Smlouva**. Plný klíč znamená „Jednotka vyžaduje klíč“, obrys „Jednotka klíč nevyžaduje“. Kliknutí nebo Enter otevře u buňky malý panel se jménem a jednotkou. Správce členů v něm může zvolit **Vyžadovat klíč** nebo **Přestat vyžadovat klíč**. Schvalovatel ve stejném panelu vyřídí obnovu podle B. Každou akci zobrazit jen s příslušným oprávněním. Čtenáři bez akcí vidí pouze stav požadavku. Popisek zpřístupnit při najetí, klávesnicí i čtečce obrazovky.
2. Přidat operaci pro jednotku, která využije společné ověření způsobilosti k registraci a audit z #1459. Server odvodí organizaci z uložené jednotky a ověří oprávnění spravovat uživatele této jednotky, aktivní členství cílového účtu a čerstvé ověření aktéra. Po volbě změny požadavku ukázat stručný náhled se jménem uživatele, jednotkou a dopadem, vyžádat důvod a potvrzení. Po zápisu zobrazit stav vrácený serverem. Při zrušení nebo chybě ponechat poslední potvrzený stav. Rozlišit požadavek na čerstvé ověření a nedostupnou registraci. Audit zaznamená jednotku, účet, aktéra a důvod. Ověřit i přímé volání jako běžný člen, správce jiné jednotky a správce jiné organizace.
3. Povinnost se vyhodnocuje při novém přihlášení k účtu. Požadavek platí, dokud jej má alespoň jedno aktivní členství, osobní nastavení nebo dřívější organizační přiřazení. Odebrání požadavku v jedné jednotce nebo ukončení členství odstraní jen příspěvek té jednotky. Ověřit více členství, případ s dřívějším organizačním přiřazením, zachování klíčů a chování staré i nové relace. Správce jednotky může změnu provést u členství ve svém rozsahu. U správce organizace nebo pracovníka mimo spravované jednotky je potřeba oprávnění spravovat organizaci. Dopad na společný účet vysvětlit při potvrzení a v nápovědě.

A může začít hned. Zapínání povinnosti správcům je až po ověření B od začátku do konce.

### B. Obnova ztraceného klíče s jedním schválením

**Jednotka → Uživatelé** je hlavní místo pro schválení. Značka v rohu klíče ukáže stav obnovy jen oprávněnému schvalovateli. Tvar samotného klíče dál vyjadřuje požadavek jednotky.

| Buňka | Po otevření panelu |
| --- | --- |
| Klíč bez značky | „Žádná ověřená žádost.“ Pokud uživatel klíč ztratil, poradit mu, aby na přihlašovací stránce zvolil **Obnovit přístup** a potvrdil e-mail. |
| Klíč s vykřičníkem | „E-mail potvrzen. Čeká na schválení.“ Zobrazit čas žádosti a jako první akci **Povolit vytvoření nového klíče**. |
| Klíč s hodinami | „Schváleno. Čeká se na vytvoření klíče.“ Ukázat platnost povolení. Další schválení nenabízet. |
| Klíč s hodinami po vypršení odkazu | „Odkaz vypršel.“ Uživateli na přihlašovací stránce nabídnout bezpečné pokračování po novém potvrzení e-mailu, pokud schválení ještě platí. Po vypršení schválení se postup řídí novou potvrzenou žádostí. |

Po volbě **Povolit vytvoření nového klíče** se obsah panelu změní na potvrzení pro konkrétní účet, například „Jana Nováková (jana@example.cz) si bude moci vytvořit nový klíč. Staré klíče přestanou fungovat a Janu odhlásíme ze všech zařízení ve všech jednotkách.“ Nabídnout **Schválit obnovu** a **Zrušit**. Po rozhodnutí načíst stav ze serveru. Značka zmizí po dokončení obnovy. Registrační odkaz dostane pouze držitel účtu.

1. Na hlavním webu přidat **Obnovit přístup** a uložit žádost vázanou na kanonický účet a organizaci. E-mail s krátkodobým jednorázovým odkazem poslat přes stávající frontu na aktuální doručovací adresu účtu. Potvrzení odkazu pouze označí žádost za ověřenou. Zavést omezení četnosti, stejnou veřejnou odpověď pro známou a neznámou adresu a spotřebování potvrzení explicitní akcí, aby odkaz nespotřeboval poštovní skener. Čekající žádost sama účet nezablokuje.
2. V nastavení uživatele jednotky navrhnout oprávnění **Může schvalovat obnovu účtu**. Oprávněný správce může více uživatelům přidělit nebo odebrat roli jednotlivě po čerstvém ověření. Schvalovatel musí mít udělenou roli pro organizaci, aktuální správní oprávnění a společnou čitelnou jednotku s držitelem účtu. Bez společné jednotky se případu ujme oprávněný operátor Festappu, pokud server nenajde jiného způsobilého místního schvalovatele. Obnova zneplatňuje klíče a relace celého účtu. Samotné oprávnění upravovat členy jednotky proto nesmí automaticky oprávnit ke schvalování obnovy dalších účtů. Server musí samostatně autorizovat udělení role i každé schválení a omezit seznam žádostí na případy, které smí aktér obsloužit.
3. Při schválení znovu ověřit, že konkrétní žádost je stále platná, potvrzená e-mailem a čeká na rozhodnutí. Server odvodí schvalovatele z ověřené relace, znovu prověří čerstvé ověření, platnou roli a schválený rozsah vůči konkrétnímu účtu. Žadatel nesmí schválit vlastní případ. Jeden oprávněný správce stačí i u privilegovaného účtu. Pokud nemůže jednat žádný místní oprávněný správce, může žádost jednou schválit určený operátor Festappu. Před implementací vymezit, jak server doloží nedostupnost místního schvalovatele. Souběžné pokusy musí skončit jediným rozhodnutím a auditním záznamem.
4. Připojit schválený případ ke stávajícímu serverovému životnímu cyklu obnovy. Pro nový postup nahradit podmínku dvou schválení, existující rozpracované případy ponechat pod jejich původní politikou. Odebrat ztracené klíče a dotčené relace včetně navazujících přístupů evidovaných stávajícím postupem. Držiteli účtu poslat přes stávající frontu jednorázový odkaz **Vytvořit nový klíč** s krátkou platností. Oprávnění platí pouze pro registraci náhrady na jeho zařízení. Při přerušení má být možné bezpečně navázat. Plný přístup vrátí až samostatné přihlášení novým klíčem. Zachovat přiřazení i osobní požadavek. Auditovat průběh a informovat držitele účtu přes stávající frontu.
5. Zpřístupnit stejnou volbu ve Flutteru i Festapp Mailu. Kde klient obnovu nedokončí, předat uživatele na hlavní web jeho organizace. V nápovědě tabulky uživatelů jednotky odkázat na postup pro případ, že je zablokovaný poslední oprávněný správce. Při nastavení klíče nabídnout zkušební přihlášení a doplnit nápovědu.

B může začít souběžně s A. Při přejímce ověřit celý průchod od žádosti přes stejnou buňku až po přihlášení držitele novým klíčem. Vyzkoušet oba tvary klíče, změny značek, ovládání klávesnicí, zrušení potvrzení a odděleně správce členů, schvalovatele i člověka s oběma právy. Otevření panelu ani schválení nesmí změnit povinnost klíče. Stávající akce **Změnit heslo** ani reset hesla nesmí povolit registraci náhrady nebo obejít přihlášení klíčem.

Nezbytné integrační případy zahrnují nepotvrzenou žádost, samotný e-mail, opakované nebo vypršené potvrzení i registrační odkaz, odebranou roli, cizí organizaci, schválení vlastního účtu, závod dvou schvalovatelů a úplnou obnovu posledního správce operátorem Festappu. Ověřit oba místní schvalovatele samostatně, odepření operátorovi při existenci způsobilého místního schvalovatele, blokaci běžného přístupu před přihlášením novým klíčem a zneplatnění starých klíčů i relací.

### C. Nabídka TOTP v Absolventském Velehradě

1. Reprodukovat se zkušebním účtem, který už má přístupový klíč. Zaznamenat verzi klienta, kanál a efektivní odpověď politiky pro organizaci 8 při prvním načtení, po opětovném otevření a po změně politiky během otevřeného dialogu. Rozlišit starší nasazenou verzi, zastaralá data a odlišnou cestu vykreslení. Flutter v aktuálním `main` tlačítko již podmiňuje načtenými příznaky `offer` a `registration`. Příčina produkčního hlášení zůstává otevřená.
2. Podle reprodukce opravit zdroj stavu nebo obnovu stavu. Při neznámé nebo vypnuté registraci skrýt nabídku přidání. Při zastaralém pokusu o přidání znovu načíst dostupnost a vysvětlit výsledek. Stávající TOTP faktor musí jít ověřit, spravovat a obnovit bez ohledu na zákaz nové registrace. V nápovědě a UI vysvětlit šestimístné kódy jako samostatný druh ověření.

#### Lokální reprodukce C ze dne 19. 12. 2026

Flutter 0.20.778+1384, základ `b199b17d9`, organizace 8, syntetický přihlášený kanál `fixture-native`, účet s uloženým klíčem a ověřeným TOTP. V `test/data_services/external_login_context_test.dart` vrací simulovaná politika při prvním načtení i opětovném otevření pro TOTP `offer=true, registration=true`. V obou případech se metoda nabídne. Při `true, false` i `false, true` nabídka zmizí a existující faktor zůstane dostupný.

Při změně během otevřeného dialogu měl původní Flutter pouze seznam uložený při otevření. Případ `stale TOTP offer disappears and existing factor remains manageable` v `profile_commands_cases.dart` ověřuje, že kliknutí nyní načte aktuální stav, vysvětlí změnu a neodešle registraci. Jde o reprodukci zastaralého stavu na testovacích datech. Verzi klienta ani odpověď produkčního kanálu Absolventského Velehradu jsme nezjišťovali. Příčina původního hlášení zůstává nepotvrzená.

### D. Čerstvé ověření přístupovým klíčem v zabezpečení účtu

1. Stav primárního přístupového klíče načítat z autoritativního stavu účtu. Současný dialog vybírá z ověřených faktorů TOTP a bezpečnostních klíčů MFA. Primární přihlašovací klíč má vlastní tok. Zobrazit jeho existenci a nabídnout **Ověřit přístupovým klíčem** jako první volbu, kde ji server a kanál podporují.
2. Použít stávající WebAuthn tok a serverovou kontrolu čerstvého ověření. Před pokračováním ověřit stejný účet, organizaci a původně potvrzený záměr. Běžnou výzvu k ověření zobrazit samostatně od chyby. Nabídnout jen skutečně dostupné náhradní metody nebo předání na správný web.
3. Ověřit účty s klíčem, s klíčem a TOTP, bez ověřovací metody, Google účet bez použitelného hesla a kanál bez podpory. Ověřit zrušení, skutečnou chybu a změnu účtu uprostřed ověření. Popsat volby v nápovědě.

D může začít hned. A využije hotové ověření, pokud ho potřebuje pro podporované správce bez použitelného náhradního způsobu. C poskytne samostatnou reprodukci chování Velehradu.

### E. Jeden aktivní přístupový klíč na účet

1. Zmapovat účty s více existujícími klíči a všechny podporované cesty zápisu, obnovy a přihlášení. Současná běžná registrace už odmítá účet s existujícím klíčem. Dodat výslovnou výměnu s ověřením funkčního klíče a použít postup B, pokud je klíč ztracený.
2. Zavést serverový přechod s jediným aktivním klíčem. Nový klíč aktivovat po ověření a v témže přechodu zneplatnit nahrazovaný klíč. Ověřit, že nedokončená registrace, zrušení nebo souběžné pokusy zachovají funkční přístup a nenechají dva aktivní klíče. Přezkoumat přechod přes GoTrue a broker včetně přerušení mezi zápisy.
3. V Account security zobrazit **Přidat přístupový klíč** při prvním nastavení a **Vyměnit přístupový klíč** u existujícího klíče. U starších účtů s více klíči použít výslovný ověřený přechod a následné přihlášení. Zachovat přístup, dokud přechod neproběhne. Pokrýt běžnou výměnu, selhání, souběh i úspěšnou obnovu.

E lze připravovat souběžně. Pro dokončení potřebuje ověřený přístup při ztrátě klíče z B a ověření stávajícím klíčem z D.

## Ověření a pořadí zavedení

- Použít režim `standard`. Pro server ověřit autorizaci a migrace, doplnit testy do existujících průchodů GoTrue/PostgREST a WebAuthn s oddělenými účty organizací 3 a 8. Pokud se změní chování sdílené autorizace HTTP API a MCP, ověřit úspěch a zamítnutí v obou transportech.
- Zapojit regresní případy do kanonických běhů `client-authentication`, `web-startup` a `webmail-contract` podle dotčených klientů. Před publikací nových nebo přesunutých testů spustit `python3 automation/ci/run.py inventory` a ověřit, že relevantní CI vstupy nové případy vykonají.
- Začít s A a reprodukcí C. B a D lze implementovat souběžně. E dokončit po B a D. Před vynucením pro správce ověřit skutečné zařízení a přístupový klíč v registrovaném kanálu, doručení e-mailu a úplnou obnovu posledního správce na kontrolovaném účtu. Aktualizovat českou, slovenskou a anglickou nápovědu k zabezpečení účtu v každé dotčené změně.

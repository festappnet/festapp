# Formátované podpisy v AV poště

## Cíl

Podpis vložený jako formátovaný obsah nebo HTML zobrazí kontaktní údaje, odkazy, obrázek a rozvržení v náhledu i v odeslané zprávě. Stejný uložený podpis funguje při psaní nové zprávy, odpovědi a přeposlání. Přijetí zprávy z Outlooku a její přeposlání slouží jako kontrolní scénář.

## Co se dnes děje

Petr Hofírek 29. prosince popsal, že podpis z Outlooku dorazil téměř beze změny a při přeposlání si zachoval vzhled. Při vložení stejného formátovaného podpisu do těla mu zůstal font a odkaz. HTML kód vložený v nastavení podpisu se nevykreslil. Přesný obsah schránky prohlížeče při vložení zatím nemáme.

Vizuální editory zprávy a podpisu zpracovávají vkládaný obsah přes omezené schéma Tiptap. Nastavení podpisu nemá vstup pro HTML zdroj a stávající filtr podpisu zahazuje inline styly. Editor zprávy má režim HTML, který už umí zachovat vybrané styly. Přeposlání přidává původní tělo do samostatné citace.

## Postup

1. Připravit zkušební podpis s tabulkovým rozvržením, vnořenou tabulkou, obrázkem, odkazy a inline styly. Pokrýt vložení vykresleného podpisu přes schránku i zadání jeho HTML kódu. Použít zkušební identitu a lokální obrazová data.
2. V nastavení podpisu doplnit zřetelný vstup pro HTML a náhled z bezpečně zpracovaného výsledku. Při vložení formátovaného podpisu zachovat podporované rozvržení. Při uložení a opětovném otevření podpisu použít stejnou reprezentaci a zachovat kompatibilitu se stávajícími podpisy.
3. Ve zprávě zpracovat vložené formátování přes existující režim HTML, pokud je vizuální editor neumí zachovat. Vložit podpis na pozici kurzoru, zachovat dosavadní text a informovat uživatele o přechodu do HTML režimu. Při vytvoření konceptu z uloženého podpisu zachovat stejné rozvržení.
4. Sjednotit povolenou strukturu a inline styly v náhledu, konceptu a odeslání. Zachovat ochranu proti aktivnímu HTML a nevyžádanému načítání vzdálených obrázků. Při přeposlání zachovat citaci a její použitelné formátování. Příčinu případného nadbytečného HTML posoudit na původním a přeposlaném e-mailu z Outlooku. Upravit českou a anglickou nápovědu v místech, kde se postup mění.
5. Ověřit obě formy vložení, uložení a znovuotevření nastavení, obnovu konceptu, odeslání, odpověď a přeposlání. Zkontrolovat finální HTML i vzhled v AV poště a na úzkém displeji. Zahrnout test bezpečného zpracování nepovolených prvků a ověřit, že textové podpisy, organizační šablony a běžné vkládání dál fungují.

Rozsah zahrnuje běžné e-mailové tabulky, bezpečné inline styly, odkazy a obrázky řešené stávajícím mechanismem. Výsledný vzhled závisí i na možnostech klienta příjemce. Rozhodnutí o změně limitů obrázků nebo datového formátu vyžaduje konkrétní zjištění ze zkušební šablony.

## Doplňující zjištění

Výchozí HTML [šablony Bubbling New Year](https://www.mail-signatures.com/signature-templates/bubbling-new-year/) obsahuje sedm obrázků přes HTTPS. Samotný banner má 234 798 bajtů a překračuje limit 192 KiB pro obrázek vložený jako soubor do podpisu. Náhled a odeslání proto zachovávají odkazy na obrázky. Náhled je načte po zvolení **Zobrazit obrázky**, u příjemce se použije nastavení jeho poštovního klienta.

Při ručním vložení zdroje mohou být technické komentáře viditelné ve zdrojovém poli. Filtr je vynechá v náhledu i ve výsledném e-mailu. Při přeposlání zprávy bez textové části sestaví Pošta textovou verzi z upraveného HTML. Zůstane v ní čitelný text původní zprávy a ve formátované verzi původní rozvržení včetně odkazů na obrázky.

## Standardy a kompatibilita

- Textová a HTML verze jsou v `multipart/alternative` v tomto pořadí. Textové části používají konce řádků CRLF. Když pošta sestavuje text z HTML, zachová použitelné cíle odkazů a popisy obrázků. [RFC 2046](https://www.rfc-editor.org/rfc/rfc2046#section-5.1.4)
- HTML a vložené obrázky s `Content-ID` patří do `multipart/related; type="text/html"`. Kořenovou částí je HTML. Samostatné přílohy patří do `multipart/mixed`. Při přeposlání přepíšeme odkazy `cid:` na identifikátory zkopírovaných příloh a rozpoznáme i procentně zakódované identifikátory ze zdroje. [RFC 2387](https://www.rfc-editor.org/rfc/rfc2387#section-3) a [RFC 2392](https://www.rfc-editor.org/rfc/rfc2392#section-2)
- Běžné přeposlání v editoru vytvoří novou zprávu s citací původního obsahu a viditelnými údaji odesílatele, data, předmětu a příjemců. Původní Bcc se do citace nepřenáší. Přeposlání originálu jako `message/rfc822` je samostatný postup pro zachování původní MIME struktury. [RFC 5322](https://www.rfc-editor.org/rfc/rfc5322#section-3.6.6), [RFC 2046](https://www.rfc-editor.org/rfc/rfc2046#section-5.2.1) a [Microsoft Outlook](https://support.microsoft.com/en-us/outlook/reply-to-or-forward-an-email-message)
- HTTPS obrázky mohou zůstat odkazované. Okamžik načtení závisí na klientovi a jeho nastavení. Chování AV pošty při náhledu odpovídá režimu s ručním načtením obrázků. [Microsoft Outlook](https://support.microsoft.com/en-gb/outlook/block-or-unblock-automatic-picture-downloads-in-classic-outlook-email-messages), [Gmail](https://support.google.com/mail/answer/145919?hl=en) a [Apple Mail](https://support.apple.com/en-euro/guide/mail/mlhlp1205/mac)
- HTML komentáře nejsou běžný obsah zprávy. Podmíněné komentáře `mso` jsou rozšíření pro klasický Outlook. Editor AV pošty při bezpečném zpracování zachová standardní HTML obsah, který je dostupný i v ostatních klientech. Výsledný vzhled závisí na podpoře HTML a CSS u příjemce. [HTML Living Standard](https://html.spec.whatwg.org/multipage/syntax.html#comments) a [HTML email development best practices](https://email.digital.nsw.gov.au/development/best-practices)

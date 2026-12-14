# Týdenní plná a kumulativní rozdílová záloha R2

Datum 14. prosince 2026. Ověření standard. Návrh posoudil model Astra 6.3 Medium.

## Cíl a hranice

Při každém běhu uchovat celý aktuální seznam veřejných a privátních souborů a soubory změněné od poslední týdenní plné zálohy. Obnova používá jeden plný základ a jeden vybraný rozdíl. První týden zůstanou všechny kompletní body, druhý týden nejnovější kompletní bod za den UTC, dále čtyři týdenní body a vždy alespoň tři nejnovější. Záloha PostgreSQL, průběžná archivace WAL a konfigurace aplikace používají stávající postupy.

Audit 31 skutečných sad naměřil 63,53 GB. Pro předpokládanou retenci 24 bodů model vyšel na 15,05 GB včetně nezměněných exportů databáze a konfigurace, při tehdejší obměně souborů. Kompatibilní čtečky v1 a v2 zůstávají potřeba po dobu uchování příslušných sad.

## Formát, ochrana a ukončení běhu

- Stávající plná sada v2 se zapíše jako týdenní základ do `backups/festapp-supabase-rehearsal-01/weekly-v3/weekly/<run_id>/`. První nový běh a první běh po nedělní hranici ve 12:00 UTC vytvoří základ. Základ se navíc přestane používat po nejvýše sedmi dnech. Chybějící nebo neověřený lokální index znamená nový plný základ.
- Nové body mimo základ jsou pod `weekly-v3/daily/` pro odpolední běh a `weekly-v3/intraday/` pro ranní běh. Pilot používá stejné třídy v `pilot-v3/`. V3 manifest uchovává `base_prefix` a `base_asset_sha256` plného v2 základu ve stejném oddílu. Dokončený manifest se zapíše až po nahrání a kontrole čtyř archivů.
- Uvnitř šifrovaného rozdílu je kompletní seznam cest, SHA-256, velikostí a metadat. Nepřítomná cesta v seznamu znamená smazání k okamžiku záběru. Chybějící obsah položky se smí převzít jen ze stejné cesty se stejnou velikostí a hashem v základu. Změny samotných metadat se obnoví z nového seznamu.
- První verze změny ověřuje plným přečtením a porovnáním hashe každého souboru. Do rozdílu nahrává pouze změněná data. Pro velké změněné objekty se případné druhé čtení ověří proti prvnímu hashi. Citlivá data se dočasně neukládají v čitelné podobě. Lokální index cesty a hashe je přístupný jen rootu a naváže se až na skutečně ověřený uložený základ. Nezměněný počet bajtů sám o sobě neprokazuje shodný obsah.
- Navržené časy zámků R2 jsou 22 dnů pro týdenní základy, 14 dnů pro pravidelné odpolední sady a 7 dnů pro ranní. Pokud odpolední běh selže, pravidlo retence ponechá ranní bod a jeho ochrana zůstává sedmidenní. Automatické prodloužení takového bodu není součástí tohoto nasazení. Správa zámků je mimo produkční zálohovací proces. Aktivní repozitář pgBackRest je mimo nové prefixy.
- Základ se nemaže, dokud jej potřebuje kterýkoli dosud existující rozdíl. Tím může být uložen déle, než trvá samotný zámek. Při neúplné evidenci nebo nesprávném hashi se úklid zastaví. Čas zámku se kontroluje pro každou část sady podle času objektu v R2. Čerstvost ověřené zálohy a stav úklidu se evidují odděleně.

## Kroky a podmínky nasazení

1. **Lokální implementace.** Rozšířit plánovač zápisu, čtečku a selektor retence. Ověřit změněný obsah, metadata, smazání, stejný název s jiným obsahem, velké soubory, neúplné nahrání, neplatný odkaz na základ, výměnu týdenního základu, smíšené formáty a přesné hranice zámků. Provozní skript při opt-in používá samostatnou složku pro evidenci pilotu. Stávající jednotky se v lokálních testech nespouštějí.
2. **Ověření obnovy.** Vytvořit syntetické zašifrované plné a rozdílové sady přes stejný kód jako produkce. Obnovit nejnovější i starší bod pouze ze sady, základu a odděleného klíče. Ověřit SHA-256, privátní soubory, metadata a bezpečný průchod do existujícího obnovovacího nástroje. Obnovovací sada mimo Hetzner musí mít dostupnou čtečku nového formátu.
3. **Pilot na produkčním zdroji bez přepnutí nebo mazání.** Ověřit aktuální přístup k očekávanému serveru a stagingu. Uložit pilotní v2 základ a v3 rozdíl. Doklady pilotu nezvyšují čerstvost ostré zálohy. Zkopírovat výsledky nezávislým R2 readerem, ověřit obnovu a změřit velikosti. Časovač původních záloh zůstává zapnutý. Pokud se pilot nevejde před další plánovaný běh, ustoupí pravidelné záloze.
4. **Zámky a postupný přechod.** Zálohovat konfiguraci Cloudflare zámků a zkontrolovat žádná širší kolidující pravidla. Nastavit a skutečně načíst zpět jen tři plánovaná pravidla v ostrém oddílu. Nasadit verzi zdrojů podle repozitářových bran, zpočátku bez ostrého mazání. Ověřit první vytvořený ostrý základ a rozdíl. Poté zkontrolovat seznam smazatelných sad ještě před zapnutím pravidelného úklidu. Data z v1/v2 přirozeně dožijí podle stejné retence. Aktualizaci dokončit ověřením stavu timerů, skutečných sad a archivace WAL.
5. **Návrat při poruše.** Zakázat ostré mazání, ponechat existující chráněné sady a přepnout běžný časovač zpět na v2. V mezidobí neuvolňovat zámky. Ověřit čerstvou plnou zálohu a dostupnost nezávislé obnovy.

Dokončení této fáze vyžaduje funkční ostrý časovač, načtené zámky, ověřené produkční body a konzistentní plán úklidu. První přirozená výměna základu je další časovaná kontrola. Lokální zkouška dokládá chování výměny před nasazením.

## Doklad ověření 14. prosince 2026

Základ z 13. prosince 02:36 UTC a sadu z 14. prosince 14:39 UTC jsme stáhli nezávislým čtecím přístupem a ověřili proti hashům manifestů. Na počítači mimo produkční server jsme vytvořili rozdíl o velikosti 413 336 280 bajtů a obnovili 5 053 objektů včetně 1 917 souborů privátní pošty. Obnovený soupis souborů se velikostmi, SHA-256 a metadaty shodoval s původní plnou sadou.

V Cloudflare byla ověřena prázdná cesta `weekly-v3/` a byla pro ni nastavena a zpětně načtena tři pravidla 22, 14 a 7 dnů. Staré zálohy, oddíl pilotu a pgBackRest leží mimo tato pravidla. Jde o předběžnou přípravu nových prázdných cest. Zapisování nových ostrých bodů závisí na schválení zdroje, pilotním běhu a následném ověření podle kroků výše.

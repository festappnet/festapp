# Změny přihlášek ve Festapp Live

Widget čeká na změnu vybrané akce přes stávající čtecí nástroj MCP. Jakmile změnu zjistí, načte stejný přehled přihlášek, vstupenek, produktů a kapacity jako dosud. Funkce využívá stávající souhlas pro jedinou akci a stávající adresu MCP.

## Zdroj změn

- Signál odvoďte z potvrzených záznamů `client_commits` a položek těchto záznamů. Zápis i záznam změny vznikají v téže transakci u stávajících vlastníků objednávek, čekací listiny, účastníků a konfigurace. Dotaz kontroluje nejvýše 32 posledních commitů vybrané akce přes stávající index. K revizi přičítá také stav kapacity formulářů a režim vstupenek z kanonického zdroje. Když změna leží mimo sledované commity, dožene ji kontrolní načtení. Ověřte přijetí přihlášky, placený i bezplatný produkt, přijetí z čekací listiny, storno, změnu kapacity a změnu seznamu účastníků.
- Nová čtecí SQL funkce vrací jen ID akce a neprůhlednou revizi. Před čtením ověří tenant, případného organizátora a aktuální právo číst příslušnou oblast. Revize je určená pro porovnání rovnosti. Nepřenáší jména, kontakty, objednávky ani obsah záznamů.
- Vydavatel přijme volbu `watch` v již existujícím nástroji `orders.registrationProducts` určeném pro Festapp Live. Bez předchozí revize vrátí aktuální revizi hned. S předchozí revizí čeká až osm sekund na změnu. Během čekání používá lehký dotaz na revizi přibližně po dvou sekundách. Po uplynutí limitu vrátí poslední zjištěný stav. Čekání mají vlastní limit čtyř souběžných požadavků na vydavatele a jeden na připojení. Při zrušení spojení čekání končí. Před vrácením výsledku platí živé ověření souhlasu.

## Obnova a ověření

1. Widget přečte výchozí revizi před prvním plným načtením. První načtení stanoví výchozí stav. Po změně revize ihned načte aktuální údaje a události vyhodnotí podle identifikátorů skutečně aktivních přihlášek nebo vstupenek. Opakovaná revize sama o sobě oslavu nevyvolá.
2. Po dočasné chybě a přibližně po minutě bez změny načte widget celý stav. Tím dožene změny mimo běžné vlastníky zápisu, časové přechody kapacity i stav po uspání Macu. Změny, které přestanou být aktivní před dalším načtením, se jako nový účastník neoslaví. Pokud issuer ještě nepodporuje čekání nebo je pro dané oprávnění nedostupné, widget zachová dosavadní interval. Odpojení ukončí čekání a odvolá přístup.
3. Ověřte SQL oprávnění, odmítnutí jiné akce, změnu revize po potvrzených zápisech, zachování stejné revize po rollbacku, čekání s časovým limitem, zrušení, obnovu připojení a jedinou oslavu při opakovaném signálu.
4. Zavaďte nejdřív kompatibilní SQL migraci, následně ověřený regionální issuer a potom nativní sestavení. Dosavadní widget dál používá původní čtecí požadavek. Na vstupenky.online ověřte přesný schválený obraz, jednu omezenou zkušební přípojku a její odvolání. Pro zkoušky vkládání přihlášek používejte oddělené testovací prostředí.

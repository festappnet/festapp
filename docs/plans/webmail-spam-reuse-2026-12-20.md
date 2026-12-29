# Opakované zprávy ve spamu Festapp Mail

1. Při živém příjmu vytvořit otisk z ověřené adresy odesílatele, předmětu,
   textové a HTML části, adres pro odpověď a otisků příloh. Ignorovat údaje
   o doručení, jako jsou příjemci, datum a Message-ID. Normalizovat konce řádků.
2. Ruční přesun do spamu uloží signál na 30 dní pro danou organizaci. Přesun
   ze spamu do doručené pošty signál zruší. Automatické třídění platnost
   neprodlouží. Stejný signál založí i jednoznačný verdikt AI, pokud se
   zpráva doručí do spamu. Ruční přesun zpět do doručené pošty potlačí
   automatické třídění shodných zpráv na 30 dní. Importované a dříve
   doručené zprávy otisk nemají.
3. Před rezervací rozpočtu ověřit výjimky a hledat aktivní signál. Shoda přeskočí
   rezervaci i volání AI. Při uložení znovu ověřit platnost signálu a použít
   stávající pravidla schránky pro výslednou složku.
4. Ověřit shodu mezi dvěma schránkami, izolaci organizací, zrušení, expiraci,
   výjimky a běžný průchod AI u změněného obsahu. Nasazení vyžaduje aplikovat
   databázovou migraci před aktualizací Workeru.

# Doplatek v zákaznickém přehledu po stornu

Při úplném stornu objednávky se vstupenkou za 1 000 EUR, slevou 10 % a zaplacenou zálohou 500 EUR přehled dál uvádí „Zbývá uhradit 400 EUR“. Platbu za vstupenku už přitom nelze provést.

1. V zákaznickém výpočtu nastavit při úplném stornu nedoplatek na nulu. Zachovat původní částku, přijaté platby a vratky. Případný storno poplatek se dál řídí pravidly organizátora a jeho samostatným vypořádáním.
2. V zákaznickém přehledu skrýt nedoplatek po stornu a zachovat přehled přijatých plateb a vratek. Přidat test i pro starší odpověď serveru s kladným nedoplatkem.
3. Na izolované testovací akci ověřit slevu a zálohu v CZK a EUR, storno před platbou, po záloze a po doplacení. Použít simulované bankovní pohyby a e-mailovou frontu bez odesílání. Opravit platební nastavení obou starších testovacích scénářů. Ověřit i samostatnou vratku a zachování využití jednorázového kódu.
4. Promítnout SQL do dopředné migrace a po splnění kontrol na přesné revizi hlavní větve aplikovat migraci podle provozního postupu. Vydat web pouze na `prod/hvezdamorska` a ověřit veřejnou verzi. V produkci nevytvářet testovací objednávky ani platební pohyby.

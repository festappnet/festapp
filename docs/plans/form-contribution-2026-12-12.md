# Příspěvek v objednávkovém formuláři

## Nákupní tok

Fair Play Events má po zadání údajů samostatný krok Podpora. U akce Cesta za
kometou šlo zvolit 20, 30 nebo 50 Kč. Vlastní částku určoval posuvník od 0 do
100 Kč s krokem 5 Kč. Výchozí volba byla 20 Kč a potvrzovací tlačítko zobrazovalo
zvolenou částku. Pozorování končí před odesláním objednávky.
[Nákupní tok akce Cesta za kometou](https://www.fairplay.events/cs/cesta-za-kometou-2026-e408/order/tickets)

Festapp nabídne jedno pole Příspěvek za objednávku. Pořadatel může změnit titulek,
přidat vysvětlení a zapnout Povinné. V editoru stránek může pole umístit i na
samostatný krok. Pole začíná prázdné. U CZK lze rychle vybrat 20, 30 či 50 Kč.
Přímé zadání částky funguje s desetinnou čárkou i tečkou. Nepovinný příspěvek
lze vynechat. Povinný příspěvek vyžaduje kladnou částku.

## Cena a životní cyklus

1. Editor ukládá typ pole, požadavek na vyplnění a jeho text do definice formuláře.
2. Web i aplikace odesílají částku pod ID pole. Server ověří viditelnou definici,
   měnu objednávky a rozsah do 1 000 000 se dvěma desetinnými místy.
3. Server přičítá příspěvek po slevě a ukládá jeho částku, měnu a titulek do
   objednávky. Příspěvek se započítá do doplatku u objednávky se zálohou.
4. Registrace na čekací listinu příspěvek přeskočí. Výběr proběhne při potvrzení
   nabídnutého místa.
5. Rekapitulace, zákaznický přehled, e-mail, proforma a nákupní měření vycházejí ze
   stejné částky. Částečné storno odečítá položky. Celkové storno ukončuje celou
   objednávku včetně příspěvku podle jejího platebního režimu.

## Ověření

- Ověřit volitelnost, kladnou částku, nulový příspěvek a odmítnutí neplatných hodnot.
- Ověřit jednu částku za objednávku s více položkami, měnu, slevu a platbu zálohy.
- Ověřit lokální průchod registrací na čekací listinu a přijetím nabídky.
- Pokrýt zákaznickou rekapitulaci, doklad, e-mail a měření cílenými regresními testy.

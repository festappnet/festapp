# Přepracování storno podmínek v Nastavení jednotky

Podklad vychází z kanonického `main` na revizi `638cdaf6c` a z pilotu Hvězdy Mořské na formuláři Silvestrovské pouti. Cílem je, aby správce po otevření viděl, kde pravidla platí, jaká sazba se použije a co musí vyřídit člověk. Změnu jednoho pravidla zvládne přímo u něj.

## Co dnes mate

- Nastavení ukáže hned aktivní vstupy. Dlouhý formulář míchá působnost, denní pásma, termíny, kurzy, výjimky a publikaci. V každém pásmu se opakují popisky, takže sazby při čtení zanikají.
- Editor při načtení dá přednost konceptu, zatímco nad poli ukazuje číslo publikované verze. Text „Publikovaná verze“ sám neříká, která pravidla právě platí a která správce jen rozpracoval.
- Režim pilotu i důvody storna jsou schované v části s měnami a termíny. Technické klíče vlastních důvodů mohou prosakovat do textu. Například nezaplacení objednávky se snadno zamění s nezaplacením jako důvodem storna.
- Editor nabízí seznam všech formulářů jako jednotlivé zaškrtávací řádky. Vybrané formuláře a dopad při změně přiřazení se mezi nimi špatně hledají.
- Simulátor spouští samostatnou akci nad hodnotami z editoru. Před jeho otevřením je potřeba vědět, zda zkouším publikovaná pravidla, uložený koncept, nebo právě rozepsané změny.

## Doporučená podoba

V **Jednotka → Nastavení** bude krátký souhrn a vstup **Storno podmínky**. Otevře jeden široký modál s přehledem, editací, simulací a kontrolou před publikací. Na telefonu se tentýž modál otevře přes celou obrazovku. Hlavička ukazuje název a stav pravidel, pata drží akce pro aktuální krok. Jednotlivé sekce se otevírají uvnitř modálu podle úkolu. Pro jednotku s více sadami pravidel se nahoře objeví výběr podle názvu. Profil s konceptem se označí jako rozpracovaný. U jednotky bez podmínek se zobrazí vysvětlení, že nové rezervace zatím používají běžné storno, a akce **Vytvořit podmínky**.

### Co správce uvidí v pilotu

> **Silvestrovská pouť – storno podmínky**
>
> **Platí od 15. 12. 2026 · Pouze modelový výpočet**
>
> **Formulář** Silvestrovská pouť do Medjugorje · začátek akce 27. 12. 2026 · **Otevřít editor formuláře**
>
> **Při stornu** Sazby lze vyzkoušet a storno skutečné rezervace zaznamenat. Finanční vypořádání u rezervací s touto verzí probíhá mimo tento postup.

| Odstoupení zákazníka před začátkem akce | Storno poplatek |
| --- | --- |
| 61 dnů a více | Ruční posouzení |
| 31–60 dnů | 20 % |
| 15–30 dnů | 50 % |
| 0–14 dnů, před začátkem | 100 % |
| Po začátku | Ruční posouzení |

Pod tabulkou bude věta „Procenta se počítají z ceny před slevami. U částečného storna se počítají z dotčených osob nebo položek.“ U přehledu výjimek budou řádky typu „Zrušení pořadatelem · sazba 0 %“ a „Nezaplacení jako důvod storna · ruční posouzení“. Režim pilotu stále určuje, co lze skutečně potvrdit. Texty názvů, času účinnosti a důvodů se skládají z aktuálních hodnot. Ukázka popisuje konkrétní pilot, ostatní jednotky mají vlastní údaje.

### Úpravy podle úkolu

| Část | Co vidím a co můžu upravit |
| --- | --- |
| Sazebník | Jeden řádek na pásmo, jednotné pořadí od nejdřívějšího storna. **Upravit sazby** otevře editaci tabulky. Základ před slevami nebo po slevách je u sazebníku. Jednotka může přidat procento, pevnou částku za osobu nebo rezervaci, nulový poplatek i posouzení. |
| Důvody a výjimky | Každý důvod má jednu srozumitelnou odpověď, například „Použít sazebník“, „Bez poplatku“ nebo „Ruční posouzení“. Vlastní důvod má viditelný název a stabilní uložený identifikátor. |
| Kde pravidla platí | Vybrané formuláře jsou vidět jako první. Každý řádek ukazuje formulář, akci a její začátek načtený z Festappu. Akce **Otevřít editor formuláře** vede přímo do existujícího editoru a respektuje jeho oprávnění. **Změnit přiřazení** nabídne vyhledávání podle akce a formuláře s počtem vybraných položek. |
| Finanční vypořádání | Viditelný režim **Pouze modelový výpočet** nebo **Vypořádání po potvrzení obsluhou**. Detail obsahuje zúčtovací měnu, měnu doplatku, kurz a jeho náhradní režim, splatnost a lhůtu vratky. První sjednaná služba a časové pásmo patří k vysvětlení toho, jak se počítají dny. |
| Vyzkoušet výpočet | Jedna akce z přehledu, která jasně označí použitý zdroj pravidel. Při výběru formuláře se datum a čas začátku předvyplní z akce a zobrazí se časové pásmo. Správce zadá okamžik modelového storna. Pro vlastní scénář může změnit i modelový začátek; údaj o akci se tím nemění. Pokud chybí začátek nebo sjednaná první služba, simulátor požádá o podklad nebo o výslovný modelový údaj. Výsledek ve třech krocích ukáže základ, poplatek a částku k doplacení nebo vrácení. Například „20 dnů před začátkem · 50 % z 4 500 Kč · uhrazeno 0 Kč · modelový doplatek 2 250 Kč“. U ručního výsledku se zobrazí konkrétní důvod. Zkouška ponechá rezervace, platby i e-maily beze změny. |

### Přechod do editoru formuláře

Řádek přiřazení propojí uložené ID formuláře s jeho skutečnou akcí a načte začátek z již existujících dat události. Datum se v pravidlech neduplikuje. U přesunuté akce se zobrazuje její aktuální datum, zatímco údaje zachycené u dřívější rezervace zůstávají její součástí. Při chybě načtení se ukáže, že datum není k dispozici. Odkaz na editor využije stávající cestu přes kontext akce a odkaz formuláře. Před odchodem z modálu s neuloženými změnami správce zvolí uložení konceptu nebo zůstane v úpravách. Návrat obnoví modál i vybraný profil.

### Otevřený konec a překryvy

Správce může zvolit **61 dnů a více** volbou **Bez horní hranice**. U posledního období těsně před akcí se zobrazuje **Až do začátku akce** s výslovným vyloučením okamžiku zahájení. Například **Od 14 dnů před akcí až do jejího začátku**. Okamžik zahájení a pozdější odstoupení se řídí pravidlem po začátku.

Otevřený horní konec dostane ve strukturovaných pravidlech vlastní hodnotu. Existující konečná pásma si zachovají význam. U známého pilotního řádku se při první řízené úpravě nabídne převod velkého čísla na skutečně otevřený konec. Hodnoty `9999` a `99999` se hromadně nepřevádějí, protože u jiných uložených podmínek mohou být skutečnými hranicemi.

Nové pásmo vznikne rozdělením stávajícího rozsahu nebo doplněním skutečné mezery. Například rozdělení **15–60 dnů** na hranici 31 nabídne **15–30** a **31–60**. Volná editace hranice ukáže překryv okamžitě u obou řádků, třeba „Den 30 je ve dvou pásmech“, a nabídne posun hranice k sousednímu dni. Uložení i publikaci překryvu zastaví také server. Skutečná mezera se vyznačí jako období s ručním posouzením.

Překryv sazeb je jiný problém než dvě sady podmínek přiřazené stejnému formuláři. Před publikací modál ukáže záměrnou výjimku z výchozích pravidel jednotky. U dvou konkurenčních přiřazení ke stejnému formuláři v době účinnosti vyžádá výslovné vyřešení; server znovu zkontroluje dopad při ukládání.

Na telefonu se tabulka složí do řádků pod sebou. Klávesnice, viditelný fokus, zavření a návrat z editoru formuláře zachovají kontrolu nad změnami.

### Změna a publikace

1. **Upravit** otevře konkrétní sekci v jednom sdíleném konceptu. Přehled dál jasně ukazuje právě účinnou verzi. Správce může přejít na **Zobrazit koncept** a porovnat ho s účinnou verzí. Opětovné načtení vrátí uložený obsah. Neuložené změny chrání stávající vzor potvrzení při odchodu.
2. **Uložit koncept** má okamžitý čitelný výsledek „Koncept uložen“. Chyba se objeví u příslušného místa s přímým návratem do sekce. Server schvaluje celý koncept jako plnohodnotná pravidla. Nedokončené části proto zůstávají rozepsané v editoru až do úspěšného uložení. Pro první dosud nepublikované podmínky se použije stávající koncept. Při souběžné změně se vlastní vstupy uchovají a obrazovka nabídne načtení aktuální revize a porovnání.
3. **Zkontrolovat a publikovat** nejdřív ukáže jen změněné sazby, důvody, režim, přiřazení a přesný okamžik účinnosti v časovém pásmu jednotky. Správce pozná, co změna udělá s novými rezervacemi. Pokud mění pravidla jiného profilu na stejném formuláři, uvidí původní i nové přiřazení. Aktivace finančního režimu je v potvrzení viditelná samostatně.
4. Výsledek rozliší **Účinná verze od…** a **Naplánovaná verze od…**. U formuláře se skutečně použitelná pravidla čtou ze stejného resolveru jako u nákupu. Samotné nejvyšší číslo verze nestačí. Starší rezervace nadále odkazují na pravidla zachycená při nákupu.

Upravit důvod **Nezaplacení** je odlišný úkol od kontroly zůstatku u neuhrazené rezervace. Neuhrazená rezervace může podle běžných pravidel vytvořit doplatek; simulátor to ukáže s nulou v přijatých platbách.

## Porovnání návrhů

**Přehled a editace po úkolech** dává správci odpověď hned při otevření a ponechává prostor pro větší počet formulářů i výjimek. Z editace se vrací ke stejnému přehledu. Tuto variantu doporučuji pro běžnou správu.

**Průvodce v několika krocích** dobře provede nového správce od přiřazení přes sazby k publikaci. Při běžné změně jedné sazby přidává další kroky. Hodí se jako cesta pro první založení, pokud při ověřování přehledu zjistíme, že uživatelé bez pomoci nevědí, kde začít.

**Podmínky jako čitelný dokument s úpravami uvnitř** usnadňují vysvětlení zákazníkovi. U jednoduchého pilotu jsou přirozené, při hromadných úpravách a složitých výjimkách přestává souvislý text stačit. Z této varianty přebíráme lidský jazyk sazebníku, viditelnost výjimek a samostatné pole pro podklad VOP.

## Architektonické hranice

- Rozhraní má tři odpovědnosti. Načte stav pravidel a přiřazení, z jednoho konceptu vytvoří editaci jednotlivých sekcí a zprostředkuje explicitní uložení, simulaci nebo publikaci. Přehled, editace a kontrola před publikací mají společný prezentační převod, který zachovává význam stávajících hodnot.
- Typované údaje konceptu v klientu nahradí pole neformálních map postupně. Adaptér na hranici API zachová stávající kontrakt, včetně účinnosti, původních identifikátorů důvodů, profilů a očekávané verze. Převod ověří duplicitní klíče důvodů před uložením mapy. Zaokrouhlení a finanční rozhodnutí zůstávají v existujícím serverovém výpočtu. Publikovaná zákaznická komunikace nadále vychází z potvrzené revize vypořádání.
- Zobrazení účinného přiřazení a dopadu změny se ověří proti kanonickému resolveru. Pokud dnešní čtecí rozhraní nedokáže vrátit účinnou i naplánovanou verzi, doplní se úzký čtecí výstup na úrovni jednotky. Použije stávající správu oprávnění a stejné rozhodování o působnosti. U neověřeného dopadu se v UI uvede, že ho zatím nelze načíst. Pravidlo vytvořené v konceptu se vydává za účinné až po potvrzení serveru.
- Úložiště stavu editoru zůstane oddělené od rozbalovací sekce Nastavení jednotky. Odeslání se zablokuje po dobu probíhající akce; načítání a opakování požadavku nesmí kombinovat odpovědi různých profilů.

## Pořadí práce

1. **Připravit čtecí souhrn.** Zafixovat příklady s účinnou verzí, účinnou verzí a konceptem, naplánovanou verzí a bez pravidel. Zavést společný převod názvů důvodů, pásem a režimu. Při zachování dnešní editace dát do modálu čitelný přehled Hvězdy i druhé jednotky.
2. **Sjednotit stav konceptu.** Oddělit uložený obsah, rozepsané změny a odpovědi při publikaci. Doplňovat přesný rozsah, účinnost, znovunačtení a konflikty pod existujícím oprávněním správce jednotky.
3. **Přepracovat sazby a výjimky.** Zavést kompaktní zobrazení, otevřený horní konec v klientu i serveru, rozdělení pásem, okamžitou validaci rozsahů a přístupnost na mobilu. Napojovat i původní pevné částky, existující vlastní důvody a varianty základu.
4. **Přepracovat přiřazení a finance.** Dodat výběr formulářů s názvem akce, skutečným datem a odkazem přímo do editoru. Ověřit návrat do modálu, překryvy přiřazení, skutečnou působnost a přehled režimu vypořádání.
5. **Připojit kontrolu před publikací a simulaci.** Ověřit sled **Upravit → Uložit koncept → Vyzkoušet výpočet → Zkontrolovat a publikovat** bez skrytých změn účinnosti, režimu nebo přiřazení.
6. **Ověřit na dvou reálných tvarech pravidel.** Pilot nakopírovat do lokálních testovacích dat a projít jako správce. Druhá jednotka použije jiné hranice, částku za osobu, základ po slevě a jiné přiřazení. Po každé vlně musí jít přečíst a uložit stávající pravidla.

## Podmínky převzetí

- Po otevření ví správce bez editace, který formulář je pokrytý, zda má režim simulace nebo vypořádání a kolik je sazba pro 15, 30, 31 a 61 dnů. U Hvězdy pozná rozdíl mezi sazbou a oprávněním odeslat finanční pokyn.
- Správce změní jedinou sazbu, uloží koncept, zavře a otevře Nastavení jednotky. Vidí uložený koncept i původní účinnou verzi. Při publikaci vidí přesně změněnou sazbu; existující rezervace si ponechá svou dřívější revizi.
- Testy pokryjí úzké zobrazení 320 a 390 px, široké zobrazení, zvětšený text a klávesnici. Součástí je skutečné rozkliknutí **Storno podmínky** přes **Nastavení jednotky** s načtenými publikovanými pravidly.
- Funkční testy pokryjí formový konflikt, plánovanou účinnost, nulu, nepokryté dny, neuhrazenou objednávku s dopočteným poplatkem, pevnou částku, existující vlastní důvod a ztrátu připojení při načítání nebo uložení. Ukládání ponechá koncept dostupný a při neúspěchu nepřepne stav na publikovaný. Samostatně se ověří ostrá hranice 30/31, dva řádky se společným dnem, dvě otevřená pásma, starší konečná hodnota, překryv při souběžné publikaci a otevření správného editoru po změně odkazu či data akce.
- Ověří se i přesný okamžik zahájení, chybějící podklad k první službě a rozdíl mezi výsledkem zkoušky a tím, co smí obsluha u reálné rezervace potvrdit. Při akceptaci ve zkušebním prostředí projde správce českými scénáři bez vysvětlování od vývojáře. Na základě jeho interpretace se upraví názvy a pořadí ovládacích prvků. Produkční pravidla Hvězdy se při této práci načítají beze změny nebo se ověřují na kopii.

# Rychlá zpětná vazba CI při ověřeném reuse

Datum 2026-12-15. Ověření standard. Astra 6.3 Medium prošla časy a rozhodování na přesné sloučené revizi `cad8cc029`.

## Výchozí měření

- [Plný PR běh](https://github.com/festappnet/festapp/pull/1414/checks) měl 13 jobů, 2355 sekund runner času a 406 sekund od startu prvního jobu do dokončení posledního. Samotný nejdelší testovací DAG měl 170 s. Paralelizace v současném rozpočtu sama nedostane tento plný vzorek na desetinu.
- Ověření stejného obsahu po sloučení do mainu využilo přímé důkazy. Přesto spotřebovalo 464 sekund runner času a 85 sekund mezi prvním a posledním jobem. Checkout zabral v součtu 133 sekund a výběr 202 sekund. Reuse už představuje přibližně pětinásobné zrychlení. Desetina proti plnému vzorku znamená přibližně 235 sekund runner času a 41 sekund celkového běhu pro stejný vzor.
- Vzorek 35 zrušených PR workflow zahrnoval 12 nedokončených jobů bez kroků a 14 dokončených úspěšných jobů. Zrušení nelze zprůměrovat na zelenou. Zachovat stávající ochranu historie a měřit příčiny konzervativní exekuce samostatně.

## Vlna A. Výběr se stejnými pravidly

Sestavit vzory vlastnictví jednou a použít stejné globy při klasifikaci skutečných cest. Zachovat výsledky pro známé, neznámé i nové testovací soubory, kroky bez přímé vazby a vstupy CI. Před publikací porovnat vlastníky i úplné fingerprinty se stejným stromem, spustit kontrakty a změřit klasifikaci samostatně i v celém výpočtu. Tato změna nezasahuje do důvěry běhů ani do release gate.

Medián tří lokálních běhů na stejném stromu a Pythonu 3.14.7. Klasifikace 11 715 cest klesla z 1,036 s na 0,040 s (26×), 13 otisků server-policy z 1,371 s na 0,171 s (8×) a všech 78 otisků z 2,731 s na 0,956 s (2,9×). Výstupy byly po každém běhu shodné. Časy nezahrnují vyhledávání důkazů přes GitHub API.

## Vlna B. Jeden plán pro souběžné ověřování

1. Zavést stínový výběr v jedné workflow jako důkazní prostředek s jediným checkoutem. Sdílet aktuální strom, hlavičky historie běhů, metadata pokusů a volání pro artefakty mezi logickými joby stejné workflow. Pro rozhodnutí dál ověřovat vlastní shody, pokus, SHA, definici, stáří a digest každé povinné jednotky. Neupravovat adresování produkčních oprávnění.
2. V nejméně 20 párech reprezentativních změn porovnat běžný režim a společný plán. Zahrnout dokumentaci, změnu checkoutu, DB migraci, změnu CI, neznámou cestu, novější neúspěch, zrušený a znovu spuštěný pokus. Vyžadovat stejnou nebo přísnější pokrývací množinu a stejný výběr skutečně nutných příprav. Samostatně měřit dobu fronty, aktivní čas, runner minuty a fallbacky.
3. Po důkazu převést plán na dynamické spouštění potřebných jednotek. Jeden důvěryhodný souhrnný job musí doložit všech 13 logických celků na přesném SHA, včetně ověření původu pro každou obejitou fyzickou exekuci. Při chybějícím, neúplném nebo záporném dokladu zachovat exekuci nebo zablokovat gate. Produkční gate změnit až po stínovém ověření a samostatné autorizaci. Vrácení obnoví dnešní fyzické joby a jejich přesné kontroly.

Pro běžnou změnu s ověřeným reuse je cílem ušetřit další dvě minuty runner času sdílením checkoutu a vyhledávání důkazů. U plného běhu sledovat odděleně Flutter kompilaci a úzká místa reálných browser testů. Desetinový cíl nesmí měnit pokrytí povinných scénářů.

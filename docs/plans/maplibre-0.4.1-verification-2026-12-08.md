# Ověření přechodu Festapp na MapLibre 0.4.1

Výchozí stav je GitHub `main` na `14c91f30a`. Festapp už používá oficiální MapLibre 0.4.0 a nemá lokální kopie jeho nativních balíčků. Změnu připravíme v samostatném worktree.

1. Porovnat skutečné vydané zdroje 0.4.0 a 0.4.1 s kódem Festappu. U ikon ověřit první zobrazení, změnu obsahu pod stejným ID, velikost při různých hustotách pixelů a opětovné načtení stylu. Prověřit také původ čekání na styl a obnovu offline balíčku.
2. Vyzkoušet přesný pin 0.4.1 a ověřit balíčky vybrané v lockfile. Zjednodušení převzít pouze tam, kde upstream pokrývá stejné chování na používaných platformách.
3. Spustit mapové regresní testy a ověřit sestavení nebo běh na dostupné platformě. Zaznamenat rozsah důkazů a případné překážky. Produkční větve a nasazení jsou mimo rozsah zkoušky.

## Zjištění

- `resolveStyleImage` se volá při chybějícím obrázku. Festapp pod stejným ID znovu registruje ikonu při změně jejího obsahu nebo hustoty pixelů. `updateImage` vyžaduje původní rozměry a zachovává původní poměr pixelů. Evidence změn a registrace ikon proto zůstávají v aplikaci.
- `MapLibreNetwork.offline` nastavuje síťový režim rendereru. Festapp při časovém limitu stylu ověří nebo obnoví vlastní offline balíček podle manifestu. Jde o samostatný krok obnovy potřebný i s 0.4.1.
- Přesný pin 0.4.1 změnil čtyři související položky v lockfile. Všechny se stahují z pub.dev.
- Stejných 126 mapových testů prošlo na 0.4.0 i 0.4.1. Testy pokrývají mimo jiné opakovanou registraci ikon, životní cyklus mapy a obnovu vlastních offline balíčků. Webové sestavení testovací aplikace s mapovým komponentem Festappu prošlo.
- V izolovaném Chrome prošel skutečný mapový komponent s lokálním stylem a značkou výchozí ikony. Značka zůstala viditelná a klikací při změně hustoty z 1× na 2×, výměně stylu i pozastavení a obnovení mapy. Testovací stránka obešla pouze úvodní splash aplikace voláním standardního signálu připravenosti.
- Sestavení testovací aplikace pro iOS simulátor prošlo s nástroji Rust z rustupu. První pokus převzal z PATH Rust od Homebrew, který neuměl zvolený simulátorový cíl. Opakování použilo pro tento proces `RUSTC="$(rustup which rustc)"` a odpovídající adresář na začátku PATH.
- Změna v aplikaci je omezená na `pubspec.yaml` a `pubspec.lock`. Provedené kontroly zahrnují běh mapového komponentu na webu a kompilaci pro iOS. Běh na fyzických zařízeních a produkční nasazení nebyly součástí ověření.
- Následně proběhl test v iOS 26.5 na simulátoru iPhonu 17. Značka se vykreslila a reagovala na klepnutí po prvním načtení, přepnutí z 1× na 2× i po výměně stylu. Během pozastavení aplikace klepnutí na značku správně ignorovala a po obnovení ho znovu zpracovala. Použitá testovací aplikace spouští skutečný mapový komponent Festappu s lokálním stylem a testovací značkou.

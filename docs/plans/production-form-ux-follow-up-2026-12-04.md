# Opravy po ověření formulářů na produkci

Audit buildu `0.20.664+1248` na vstupenky.online našel chybu při otevírání
plánku v ukázce a náhledu, chybný přístupný název plánku a prázdný dialog
popisu produktu v režimu pro čtení. V QA návrhu prošlo vkládání a přesun
otázek přes osnovu i validace prázdné produktové otázky.

## Rozsah a kritéria

1. **Náhled míst.** Načíst plánek přes stávající čtecí rozhraní se stávajícími
   přístupovými pravidly. Výběr, opětovné otevření a odebrání místa v náhledu
   probíhají v relaci formuláře. Simulace nepřebírá ani neukládá rezervační
   oprávnění. Přístupný název dialogu odpovídá plánku. Běžný prodej dál
   používá serverové rezervace a jejich obnovu po výpadku.
2. **Produkty.** Prázdný popis v zobrazení pro čtení nemá akci. Vyplněný popis
   se zobrazí v čtecím dialogu. Editor odliší sklad celkem od limitu na
   účastníka a při vypnutí a opětovném zapnutí v otevřeném dialogu zachová
   rozepsaný limit. Kupující dostane u výběru množství informaci, že při
   nákupu více kusů platí jedna sada odpovědí pro všechny kusy.
3. **Regresní ověření.** Prohlížeč přes testovací SQL načte plánek,
   vybere místo, znovu otevře plánek a dokončí náhled. Ověří, že v databázi
   nevznikla rezervace ani vazba na objednávku. Další průchod ověří běžnou
   rezervaci i obnovu po výpadku, včetně přiřazení místa ke vstupence.
   Test množství projde se skutečným výpočtem ceny a test editoru ověří
   přesun přetažením a zachování limitu.
4. **Nasazení a kontrola.** Po úspěšných kontrolách GitHubu pro přesný commit
   nasadit pouze vstupenky.online. Na živé verzi ověřit načtení plánku
   a simulovaný výběr v ukázce a v náhledu vyhrazeného QA pořadatele.

# Verdikty a štítky spamu v AV poště

| Verdikt | Doručení | Štítek |
| --- | --- | --- |
| Bez podezření | Doručené | Bez štítku |
| Podezření na spam | Doručené | Podezření na spam |
| Jasný spam | Spam | Jasný spam |

1. Zadat modelu Clef Flash tři přímo pojmenované možnosti. Validovat odpověď poskytovatele a použít zvolenou kategorii. Zachytit potvrzený vzor phishingu s odznakem Meta i při chybném verdiktu modelu.
2. Uložit ověřený verdikt ve stejné transakci jako doručení. Dodržet výjimky pro důvěryhodné odesílatele, rozpočet, přednost pravidel schránky a bezpečné doručení při chybě. Starší zprávy ponechat bez dodatečné klasifikace.
3. Zobrazit lokalizovaný systémový štítek v seznamu a u konkrétní zprávy. Ve sloučeném zobrazení doručené pošty označit konverzaci, pokud podezření nese některá její doručená zpráva.
4. Ověřit všechny tři verdikty, falešnou nabídku odznaku, chyby služby, výjimky a chování při kombinaci staré a nové verze. Aktualizovat nápovědu a připravit migraci pro nasazení před vydáním Workeru.

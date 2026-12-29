# Otevření cílové stránky z mobilní notifikace

První mobilní vydání je Absolventský Velehrad (`prod/absolventskyvelehrad`).
Kanonická organizace v aktivovaném backendu je 8. Směrování sdílí všechny aplikace Festapp s podporou účastnického rozhraní.

- [x] Reprodukovat ztrátu cíle na serveru. Test sestavení payloadu pro úklid
  selhal, protože `web_url` je pouze pro web a mobilní `data` chybí.
- [x] Doplnit do všech běžných push payloadů typ, akci a povolenou stránku.
  Zachovat příjemce, webové adresy a zvláštní obsluhu webmailu.
- [x] Zachytit klepnutí dříve, než se připojí navigátor. Po sestavení první
  trasy otevřít správnou akci a stránku. Pro starší zprávy bez cíle použít
  stávající Novinky. Při změně akce ověřit kontext obvyklým způsobem.
- [ ] Ověřit studený a teplý start, různé akce, starý a neplatný payload,
  vykreslenou stránku a všechny stávající typy výběru příjemců.
  Simulátor má ověřit i předání klepnutí aplikaci. FCM a APNs ověřit
  samostatně, pokud je k dispozici izolované zařízení s testovacím odběrem.
- [ ] Publikovat opravu po kontrolách CI. Nasadit funkci `notify` z ověřeného
  main a ověřit přijetí cílových metadat bez rozesílání uživatelům.
- [ ] Vydat Android a iOS pro vybranou variantu ze stejného kanonického
  buildu. Zpětně ověřit stav produkční distribuce.

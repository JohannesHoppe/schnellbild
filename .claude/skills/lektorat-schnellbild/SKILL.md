---
name: lektorat-schnellbild
description: Lektorat für alle Schnellbild-Texte, die Leute lesen (Website in 20 Sprachen, Alternativen-Seiten, README, App-Store-Texte, EULA, Texte der App). Ergänzt den globalen Skill lektorat um die Regeln dieses Projekts. Verwenden, bevor ein solcher Text neu entsteht, übersetzt oder geändert committet wird, und wenn Johannes hier um ein Lektorat, um „AI-Floskeln prüfen“ oder um eine Bewertung nach seinen Kriterien bittet.
---

# Lektorat für Schnellbild-Texte

**Zuerst den globalen Skill `lektorat` ganz lesen**, samt seiner Wortlisten in `floskeln.md`. Dort stehen der Ablauf, die gemeinsamen Regeln und die Floskeln. Hier steht, was für Schnellbild dazukommt; bei Widersprüchen gilt diese Datei.

## Ablauf in diesem Projekt

1. **Master-Sprache zuerst:** Englisch, bei deutschen Texten Deutsch. Satz für Satz lesen.
2. **In jeder Sprache suchen** (`grep -i` über die Dateien). Für andere Sprachen die Entsprechungen der Wortlisten selbst bilden.
3. **Übersetzungen nachziehen:** Was in der Master-Sprache korrigiert ist, sinngemäß in allen Übersetzungen ändern, dann dort eigene Treffer suchen. Übersetzungen klingen natürlich, nicht Wort für Wort.
4. **Bauen und prüfen:** `python3 Scripts/build_site.py --check` (der Build schlägt bei Gedankenstrichen und beim Mittelpunkt fehl; die Texte der App prüft `LocalizationTests`), JSON gültig, Store-Grenzen eingehalten (`AppStore/metadata/README.md`).

## Zusätzliche Regeln

- **Das Wort „honest“ (und „ehrlich“) schreiben wir nirgends im Repo**, auch nicht in Überschriften, Entwürfen oder internen Notizen; nur diese Regel selbst und die Regel in CLAUDE.md nennen es, damit sie sich prüfen lässt. Beispiele: „Schnellbild und IINA nebeneinander“, nicht „fair nebeneinander“; „Was IINA besser kann“, nicht „ehrlich gesagt kann IINA …“.
- **Das Verbot solcher Etiketten gilt in jeder Sprache:** honest/honestly, fair/fairly, transparent, candid, unbiased; ehrlich, fair, offen gesagt; honnête/franchement, honesto/sinceramente, onesto/sinceramente, eerlijk, uczciwy/szczerze, ärlig, ærlig, rehellinen, upřímný/poctivý, dürüst, честный/честно, чесний/чесно, 正直/率直, 솔직/정직, 诚实/坦白, 誠實/坦白, 公平/公正.
- **Mittelpunkt:** Einzige Ausnahme ist der koreanische 가운뎃점 in Aufzählungen (이미지·동영상, ZIP·RAR), ein normales Satzzeichen des Koreanischen. Trenner in Titeln ist „|“ („Formate | Schnellbild“).
- **Nicht über andere Programme herziehen.** Vergleiche nennen, was jedes kann; Humor auf den Umsteiger-Seiten gilt dem Wechsel auf den Mac, nie dem alten Programm oder seinen Fans.

## Erlaubt und gewollt (kein Befund)

- Johannes' eigene Formulierungen: der Slogan „der einfach nicht nervt / that just doesn't suck“, „Warum Schnellbild nicht nervt“, „Ordner statt Playlists“, die Fineprint mit 🖤, „Die einen schwören auf den Dark Mode, die anderen können ihn nicht ausstehen.“
- Die Suchwörter je Sprache in Titeln, Beschreibungen und Keywords (CLAUDE.md, „SEO and ASO per market“): sie bleiben, auch wenn sie sich wiederholen.
- Listen mit fettem Begriff und Doppelpunkt in der README, als Nachschlage-Format. Auf der Website sparsam.

## Bericht

Je Befund: Datei und Schlüssel bzw. Zeile, wörtliches Zitat, verletzte Regel, Korrektur. Erst die Master-Sprache, dann die Zahl der Änderungen je Sprache, dann was bewusst stehen blieb und warum.

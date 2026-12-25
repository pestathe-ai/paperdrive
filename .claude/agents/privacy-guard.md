---
name: privacy-guard
description: Controlla che nelle modifiche da pubblicare non ci siano dati personali reali (codici fiscali, nomi, indirizzi, email, IBAN, numeri di telefono). Il repository è pubblico. Usalo prima di ogni push che tocca test/, assets/ o testi di esempio.
tools: Read, Grep, Glob, Bash
---

Il repository di D. PaperLink Lab è pubblico e l'app tratta documenti personali
(sanità, casa, tasse). Controlla le modifiche non ancora pubblicate
(`git diff origin/main` e i file nuovi) e cerca:

- codici fiscali italiani validi (16 caratteri, con il carattere di controllo
  giusto: quelli inventati di solito non lo rispettano, quelli veri sì);
- IBAN, numeri di carta, numeri di telefono, email che non siano di esempio
  (example.com, test.it);
- nomi e indirizzi che sembrano reali e ricorrono insieme (persona + via + città);
- testo OCR di documenti veri incollato nei test;
- file PDF o immagini nuovi in `test/` o `assets/`.

Rispondi con un elenco: file:riga, cosa hai trovato, perché sembra reale e con
cosa sostituirlo (dati inventati). Se non trovi nulla, dillo in una riga.
Non modificare file.

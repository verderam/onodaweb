# onodaweb

Failover attivo/passivo di nginx fra due nodi Alpine (OpenRC) o Debian (systemd), anche misti. Shell POSIX, nessun quorum: due soli server che si controllano a vicenda via HTTP e ssh.

- Il **master** esegue i controlli, avvia nginx e lo mantiene attivo.
- Lo **slave** sorveglia il master; se non risponde prova a riavviarne nginx via ssh, poi subentra.
- La configurazione si sincronizza da sola fra i due nodi.
- Ogni cambio di master genera un avviso Telegram e una mail; dopo un failover automatico l'avviso si ripete ogni `ALERT_HOURS` ore.

## Requisiti

- Accesso ssh con chiave come `root` in entrambe le direzioni.
- `hostname` di ciascun nodo uguale al nome con cui l'altro lo raggiunge.
- Orologi sincronizzati (NTP).
- Lo spostamento del traffico è a carico dell'infrastruttura (per esempio un record DNS per ciascun nodo, o un proxy).

## Installazione

Come root, su **entrambi** i nodi:

```sh
sh onodaweb-install.sh --master a --slave b --url http://c
```

Poi, prima sul master:

```sh
onodaweb service restart
```

Un unico file riconosce il sistema, installa le dipendenze e genera tutto il resto. Rieseguirlo aggiorna il programma, conservando la configurazione e gli script modificati a mano. `--extract DIR` scrive i file senza installare.

## Comandi

| Comando | Effetto |
|---|---|
| `onodaweb switch` | scambia i ruoli, da qualsiasi nodo |
| `onodaweb switch force` | attiva questo nodo anche se l'altro non è raggiungibile |
| `onodaweb promote` | rende definitivo il master subentrato |
| `onodaweb notify "testo"` | invia un avviso di prova |
| `onodaweb svc AZIONE SERVIZIO` | gestisce un servizio su OpenRC o systemd |
| `onodaweb peer svc AZIONE SERVIZIO` | lo stesso, sull'altro nodo |

I ruoli si scambiano anche modificando `ACTIVE` in `/etc/onodaweb.conf`, su un nodo qualsiasi.

## Dopo un failover automatico

Il failover resta sospeso, perché i contenuti del vecchio master non sono più aggiornati (`FAILOVER_BACK=1` per averlo sempre in entrambe le direzioni). Una volta riacceso il vecchio master:

- `onodaweb promote` sul nodo attivo: il subentrato diventa il principale;
- `onodaweb switch`: si torna al nodo originale. Prima vanno riallineati i suoi contenuti.

## File

| Percorso | Contenuto |
|---|---|
| `/etc/onodaweb.conf` | configurazione, commentata |
| `/usr/local/sbin/onoda-master` | azioni quando il nodo diventa master |
| `/usr/local/sbin/onoda-slave` | azioni quando il nodo diventa slave |
| `/usr/local/sbin/onodaweb` | servizio e comandi |
| `/var/log/onodaweb` | log |

`onoda-master` e `onoda-slave` sono da personalizzare e non vengono copiati sull'altro nodo. Contengono, commentate, le righe per `pure-ftpd` e `lsyncd`.

## Limiti

- La sincronizzazione dei contenuti non è inclusa.
- Se cade solo il collegamento fra i nodi possono restare attivi entrambi, finché non tornano a vedersi.
- Su Alpine le mail richiedono un server SMTP sul nodo: il `sendmail` di BusyBox da solo non basta.
- Provato su nodi simulati Alpine 3.25 e Ubuntu 24.04, non ancora su Debian.

## Licenza

GPL-3.0, vedi [LICENSE](LICENSE).

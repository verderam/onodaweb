#!/bin/sh
# Installatore di onodaweb: failover di nginx fra due nodi.
# Riconosce il sistema: Alpine (apk, OpenRC) oppure Debian e derivate (apt,
# systemd). Eseguire come root su ENTRAMBI i nodi, anche di tipo diverso.
# Rieseguirlo aggiorna il programma; i valori in /etc/onodaweb.conf e gli script
# onoda-master e onoda-slave modificati a mano restano intatti.

usage() {
	cat <<'EOF'
uso: sh onodaweb-install.sh [opzioni]
  --master HOST   hostname del primo nodo             (predefinito: a)
  --slave HOST    hostname del secondo nodo           (predefinito: b)
  --url URL       HEALTYURL, indirizzo da sorvegliare (predefinito: http://c)
  --start         avvia (o riavvia) subito il servizio
  --extract DIR   scrive soltanto i file in DIR, senza installare
Le prime tre valgono solo se /etc/onodaweb.conf non esiste ancora.
EOF
}

ERR=0
ok()   { echo "  ok      $*"; }
warn() { echo "  AVVISO  $*"; }
bad()  { echo "  ERRORE  $*"; ERR=1; }
die()  { echo "ERRORE: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
START=0 O_MASTER='' O_SLAVE='' O_URL='' EXTRACT=''
while [ $# -gt 0 ]; do
	case $1 in
		--master|--slave|--url|--extract)
			[ -n "${2:-}" ] || die "manca il valore di $1"
			case $2 in *[!A-Za-z0-9._:/?=%@,+~-]*) die "carattere non ammesso in $1: $2" ;; esac
			case $1 in
				--master) O_MASTER=$2 ;;
				--slave) O_SLAVE=$2 ;;
				--url) O_URL=$2 ;;
				--extract) EXTRACT=$2 ;;
			esac
			shift ;;
		--start) START=1 ;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
	esac
	shift
done

# ------------------------------------------------------------ file generati ---
write_daemon() { cat <<'ONODAWEB_EOF'
#!/bin/sh
# onodaweb - failover di nginx fra due nodi Alpine (OpenRC) o Debian (systemd)
# Il servizio e' residente su entrambi i nodi:
# master: esegue i controlli, avvia nginx e lo mantiene attivo
# slave:  sorveglia il master e, se necessario, subentra
# Una modifica a /etc/onodaweb.conf su un nodo qualsiasi viene rilevata, applicata
# e copiata sull'altro: per scambiare i ruoli basta cambiare ACTIVE.
# Le azioni legate ai ruoli stanno in onoda-master e onoda-slave.
#
# Uso: onodaweb                              servizio (avviato da OpenRC/systemd)
#      onodaweb nginx start|stop|restart|status|test
#      onodaweb service restart|status
#      onodaweb switch                       scambia i ruoli (da qualsiasi nodo)
#      onodaweb switch force                 questo nodo diventa master anche se
#                                            l'altro non e' raggiungibile
#      onodaweb promote                      rende definitivo il master attuale: da
#                                            qui in poi e' lui il nodo principale
#      onodaweb peer svc|nginx ...           lo stesso comando sull'altro nodo
#      onodaweb notify TESTO                 avviso Telegram e mail
#      onodaweb svc start|stop|restart|reload|status SERVIZIO
# I comandi nascondono il sistema di init: li usa anche l'altro nodo via ssh,
# cosi' i due nodi possono avere distribuzioni diverse

CONF=/etc/onodaweb.conf
LOG=/var/log/onodaweb
RUN=/run/onodaweb
LIB=/var/lib/onodaweb
STATE=$LIB/state
ALERTED=$LIB/alert-hour
ON_MASTER=/usr/local/sbin/onoda-master
ON_SLAVE=/usr/local/sbin/onoda-slave
PEERCONF=$RUN/peer.conf
SELF=/usr/local/sbin/onodaweb
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
export PATH LC_ALL
umask 077

HOST=$(hostname)
ROLE=-
PEER=

# ---------------------------------------------------------------- utilita' ---
log() { # livello messaggio
	lvl=$1; shift
	echo "$(date '+%Y-%m-%d %H:%M:%S') $HOST [$ROLE] $lvl: $*" >> "$LOG"
}
die() { log ERRORE "$*"; exit 1; }
# Registra un problema solo quando cambia, per non riempire il log.
# Ogni argomento (ssh, http, conf...) ha la propria memoria
note() { # argomento messaggio
	eval "[ \"\$N_$1\" = \"\$2\" ]" && return 0
	eval "N_$1=\$2"
	log ERRORE "$2"
}
clear_note() { # argomento [messaggio di ripristino]
	eval "[ -n \"\$N_$1\" ]" || return 0
	eval "N_$1="
	[ -z "${2:-}" ] || log INFO "$2"
}
ms2s() { awk -v m="$1" 'BEGIN { printf "%.3f", m / 1000 }'; }
is_num() { case $1 in ''|*[!0-9]*) return 1 ;; esac; }

# Riavvio di se stesso: stesso PID, configurazione riletta da zero
reexec() { exec "$SELF"; }

# ---------------------------------------------------------- sistema di init ---
if [ -d /run/systemd/system ]; then
	svc() { # azione servizio
		case $1 in
			status) systemctl is-active --quiet "$2" ;;
			# reset-failed: azzera anche il limite di riavvii ravvicinati
			start|restart) systemctl is-active --quiet "$2" || systemctl reset-failed "$2"; systemctl "$1" "$2" ;;
			*) systemctl "$1" "$2" ;;
		esac >/dev/null 2>&1 </dev/null
	}
else
	# env -i: evita che rc-service erediti le variabili RC_* di questo servizio
	rc() { env -i PATH="$PATH" rc-service "$@"; }
	svc() { # azione servizio
		case $1 in
			# zap: azzera l'eventuale stato "crashed"
			start) rc "$2" status || rc "$2" zap; rc "$2" start ;;
			*) rc "$2" "$1" ;;
		esac >/dev/null 2>&1 </dev/null
	}
fi

case ${1:-} in
	''|switch|promote|peer|notify) ;;
	svc)
		case ${2:-}/${3:-} in
			*/|*/onodaweb) ;;
			stop/*) svc stop "$3"; ! svc status "$3"; exit ;;
			start/*|restart/*|reload/*|status/*) svc "$2" "$3"; exit ;;
		esac
		echo "uso: $0 svc start|stop|restart|reload|status SERVIZIO" >&2; exit 2 ;;
	nginx)
		case ${2:-} in
			test) nginx -t >/dev/null 2>&1; exit ;;
			status) svc status nginx; exit ;;
			start) svc start nginx; sleep 1; svc status nginx; exit ;;
			# reload non interrompe le connessioni e, se la configurazione
			# e' errata, non ferma un nginx funzionante
			restart) nginx -t >/dev/null 2>&1 && svc reload nginx || svc start nginx; exit ;;
			stop) svc stop nginx; ! svc status nginx; exit ;;
		esac
		echo "uso: $0 nginx start|stop|restart|status|test" >&2; exit 2 ;;
	service)
		case ${2:-} in restart|status) svc "$2" onodaweb; exit ;; esac
		echo "uso: $0 service restart|status" >&2; exit 2 ;;
	*) echo "uso: $0 [nginx start|stop|restart|status|test | service restart|status | switch [force] | promote | svc AZIONE SERVIZIO | peer COMANDO | notify TESTO]" >&2; exit 2 ;;
esac

# ----------------------------------------------------------- configurazione ---
# Valore di una variabile in un file di configurazione
conf_get() ( # file variabile
	unset MASTER SLAVE ACTIVE HEALTYURL TRY TIMEOUT INTERVAL VERSION FAILOVER_AT FAILOVER_MODE
	. "$1" >/dev/null 2>&1
	eval "printf %s \"\$$2\""
)

# Scrive su stdout il motivo per cui il file non e' valido
conf_check() ( # file
	[ -s "$1" ] || { echo "file assente o vuoto"; exit 1; }
	sh -n "$1" 2>/dev/null || { echo "errore di sintassi"; exit 1; }
	unset MASTER SLAVE ACTIVE HEALTYURL TRY TIMEOUT INTERVAL VERSION
	. "$1" >/dev/null 2>&1
	for v in MASTER SLAVE ACTIVE HEALTYURL; do
		eval "[ -n \"\$$v\" ]" || { echo "parametro $v mancante"; exit 1; }
	done
	for v in TRY TIMEOUT INTERVAL VERSION; do
		eval "is_num \"\$$v\"" || { echo "parametro $v mancante o non numerico"; exit 1; }
	done
	[ "$MASTER" != "$SLAVE" ] || { echo "MASTER e SLAVE coincidono"; exit 1; }
	case $HOST in "$MASTER"|"$SLAVE") ;; *) echo "hostname '$HOST' diverso sia da MASTER ($MASTER) sia da SLAVE ($SLAVE)"; exit 1 ;; esac
	case $ACTIVE in "$MASTER"|"$SLAVE") ;; *) echo "ACTIVE ($ACTIVE) diverso sia da MASTER sia da SLAVE"; exit 1 ;; esac
)

conf_sum() { cksum < "$CONF" 2>/dev/null; }

# Ricorda l'ultima configurazione gestita, per riconoscere le modifiche manuali
save_state() {
	echo "$(conf_sum | tr ' ' _) $(conf_get "$CONF" VERSION) $(conf_get "$CONF" FAILOVER_AT) $(conf_get "$CONF" ACTIVE)" > "$STATE"
}

# Imposta parametri nel file, conservando il resto
conf_set() { # NOME=valore...
	cp "$CONF" "$CONF.tmp.$$" || return 1
	for kv in "$@"; do
		awk -v k="${kv%%=*}" -v l="$kv" '
			$0 ~ "^[ \t]*" k "=" { if (!x++) print l; next }
			{ print }
			END { if (!x) print l }
		' "$CONF.tmp.$$" > "$CONF.tmp2.$$" && mv "$CONF.tmp2.$$" "$CONF.tmp.$$" || return 1
	done
	mv "$CONF.tmp.$$" "$CONF"
}

# Modifica manuale senza incremento di VERSION: lo fa il servizio, altrimenti
# l'altro nodo non potrebbe sapere quale configurazione e' piu' recente
bump_if_edited() {
	[ -s "$STATE" ] || return 0
	read -r osum ov ot oa < "$STATE"
	[ "$(conf_sum | tr ' ' _)" != "$osum" ] || return 0
	is_num "$ov" || return 0
	is_num "$ot" || ot=0
	v=$(conf_get "$CONF" VERSION)
	t=$(conf_get "$CONF" FAILOVER_AT); is_num "$t" || t=0
	[ "$t" -le "$ot" ] || return 0
	# Master cambiato senza un nuovo failover automatico: scambio manuale
	if [ -n "$oa" ] && [ "$(conf_get "$CONF" ACTIVE)" != "$oa" ] && [ "$(conf_get "$CONF" FAILOVER_MODE)" != manual ]; then
		conf_set FAILOVER_MODE=manual
	fi
	[ "$v" -le "$ov" ] || return 0
	conf_set "VERSION=$((ov + 1))" && log INFO "modifica manuale di $CONF: VERSION portata a $((ov + 1))"
}

load_conf() {
	# Senza una configurazione valida attende che venga corretta
	until why=$(conf_check "$CONF"); do
		note conf "$CONF non valido ($why): attendo la correzione"
		sleep 5
	done
	bump_if_edited
	SUM=$(conf_sum)
	save_state
	apply_conf
}

apply_conf() {
	. "$CONF"
	is_num "$RETRYDELAY" || RETRYDELAY=1000
	is_num "$STARTDELAY" || STARTDELAY=30
	is_num "$SYNCINTERVAL" || SYNCINTERVAL=15
	is_num "$FAILOVER_HOLD" || FAILOVER_HOLD=300
	is_num "$FAILOVER_AT" || FAILOVER_AT=0
	MAILTO=${MAILTO-root}
	[ "$FAILOVER_MODE" = auto ] || FAILOVER_MODE=manual
	is_num "$ALERT_HOURS" && [ "$ALERT_HOURS" -le 23 ] || ALERT_HOURS=4
	# Dopo un failover il master puo' essere $SLAVE: conta solo "l'altro nodo"
	if [ "$HOST" = "$MASTER" ]; then PEER=$SLAVE; else PEER=$MASTER; fi
	if [ "$HOST" = "$ACTIVE" ]; then ROLE=MASTER; else ROLE=SLAVE; fi
}

# Riparte se il file e' cambiato (modifica manuale o copia dall'altro nodo).
# Se la modifica non e' valida continua con la configurazione in uso
check_conf_changed() {
	if [ "$(conf_sum)" = "$SUM" ]; then clear_note conf; return 0; fi
	if why=$(conf_check "$CONF"); then
		log INFO "configurazione modificata: riavvio"
		reexec
	fi
	note conf "modifica di $CONF ignorata: $why"
}

# --------------------------------------------------------------- altro nodo ---
SSHOPTS="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2"
rsh()     { timeout 30 ssh -n $SSHOPTS "root@$PEER" "$@" 2>/dev/null; }
peer_ok() { rsh true; }
push_conf() {
	timeout 30 ssh $SSHOPTS "root@$PEER" \
		"umask 077; cat > $CONF.tmp && mv $CONF.tmp $CONF" < "$CONF" 2>/dev/null
}

# Confronta la configurazione con quella dell'altro nodo, al massimo ogni
# SYNCINTERVAL secondi. Se l'altra e' piu' recente la adotta e riparte; se e'
# piu' recente la propria, la copia di la'. Ordine: VERSION, poi FAILOVER_AT.
NEXT_SYNC=0
TIE=0
sync_conf() {
	now=$(date +%s)
	[ "$now" -ge "$NEXT_SYNC" ] || [ "$NEXT_SYNC" -gt $((now + SYNCINTERVAL)) ] || return 0
	NEXT_SYNC=$((now + SYNCINTERVAL))

	if ! peer_ok; then
		note ssh "$PEER non raggiungibile via ssh"
		return 0
	fi
	clear_note ssh "$PEER di nuovo raggiungibile via ssh"
	rsh "cat $CONF" > "$PEERCONF"
	# Modifica locale in corso: la gestisce prima check_conf_changed
	[ "$(conf_sum)" = "$SUM" ] || { NEXT_SYNC=0; return 0; }
	cmp -s "$CONF" "$PEERCONF" && { clear_note sync; TIE=0; return 0; }

	if why=$(conf_check "$PEERCONF"); then
		pv=$(conf_get "$PEERCONF" VERSION)
		pt=$(conf_get "$PEERCONF" FAILOVER_AT); is_num "$pt" || pt=0
		pa=$(conf_get "$PEERCONF" ACTIVE)
	else
		note sync "configurazione di $PEER non valida ($why): la ignoro"
		return 0
	fi
	info="$HOST: ACTIVE=$ACTIVE v$VERSION/$FAILOVER_AT, $PEER: ACTIVE=$pa v$pv/$pt"

	newer=$(awk -v v="$VERSION" -v t="$FAILOVER_AT" -v pv="$pv" -v pt="$pt" -v h="$HOST" -v p="$PEER" 'BEGIN {
		if (pv != v) print (pv + 0 > v + 0) ? "peer" : "local"
		else if (pt != t) print (pt + 0 > t + 0) ? "peer" : "local"
		else print (p "" < h "") ? "tie-peer" : "tie-local" }')
	# A parita' di versione puo' esserci una modifica manuale appena fatta,
	# non ancora numerata dal servizio: decide solo al confronto successivo
	case $newer in
		tie-*) TIE=$((TIE + 1)); [ "$TIE" -gt 1 ] || return 0 ;;
	esac
	case $newer in
		peer|tie-peer)
			if [ "$newer" = tie-peer ]; then
				log ERRORE "configurazioni diverse a parita' di VERSION: prevale $PEER, copia locale in $CONF.old ($info)"
			elif [ "$ROLE" = MASTER ] && [ "$pa" != "$HOST" ]; then
				log ERRORE "la configurazione piu' recente assegna il ruolo a $pa: lo cedo ($info)"
			else
				log INFO "adotto la configurazione piu' recente di $PEER ($info)"
			fi
			cp "$CONF" "$CONF.old"
			cat "$PEERCONF" > "$CONF.tmp.$$" && mv "$CONF.tmp.$$" "$CONF" || die "impossibile aggiornare $CONF"
			save_state
			reexec ;;
		local)
			if push_conf; then
				clear_note sync
				log INFO "configurazione piu' recente copiata su $PEER ($info)"
				# Riavvio immediato, senza attendere che se ne accorga da solo
				rsh "$SELF service restart" || log ERRORE "riavvio di onodaweb su $PEER non riuscito"
			else
				note sync "copia della configurazione su $PEER non riuscita"
			fi ;;
		tie-local)
			note sync "configurazioni diverse a parita' di VERSION: prevale questa ($info)" ;;
	esac
}

# ---------------------------------------------------------------- controlli ---
# L'altro nodo serve HEALTYURL? 0 = risposta 20x entro TRY tentativi.
# CODE = ultimo codice (000 = nessuna risposta).
# --connect-to interroga proprio quel nodo, mantenendo l'host dell'URL: se il
# nome ha un record DNS per ciascun nodo, una richiesta normale riuscirebbe
# anche quando risponde soltanto l'altro
probe() {
	CODE=$(curl -s -o /dev/null -w '%{http_code}' --connect-to "::$PEER:" \
		--max-time "$(ms2s "$TIMEOUT")" "$HEALTYURL" 2>/dev/null)
	CURLRC=$?
	CODE=${CODE:-000}
	case $CODE in 20?) return 0 ;; esac
	return 1
}
healthy() {
	n=0
	until probe; do
		n=$((n + 1))
		[ "$n" -lt "$TRY" ] || return 1
		sleep "$(ms2s "$RETRYDELAY")"
	done
}
# Come healthy, ma "connection refused" (7) e' gia' una risposta certa:
# evita attese inutili al master che deve partire
peer_serving() {
	n=0
	until probe; do
		[ "$CURLRC" != 7 ] || return 1
		n=$((n + 1))
		[ "$n" -lt "$TRY" ] || return 1
	done
}

# Punto d): questo nodo e' collegato alla rete? Si ferma al primo successo
connected() {
	for u in "$TESTURL1" "$TESTURL2"; do
		[ -n "$u" ] && curl -s -o /dev/null --max-time 3 "$u" 2>/dev/null && return 0
	done
	for i in "$TESTIP1" "$TESTIP2" "$(ip route 2>/dev/null | awk '$1 == "default" && $2 == "via" { print $3; exit }')"; do
		[ -n "$i" ] && ping -c 1 -W 2 "$i" >/dev/null 2>&1 && return 0
	done
	return 1
}

# ----------------------------------------------------------- cambio di ruolo ---
nginx_running() { svc status nginx; }
# Ruolo gia' applicato dagli script in questa sessione (vuoto dopo il boot).
applied() { cat "$RUN/role" 2>/dev/null; }

# Il failover automatico parte solo dal nodo principale ($MASTER): dopo un
# cambio di master i contenuti dell'altro nodo non sono piu' aggiornati
protected() { [ "$ACTIVE" = "$MASTER" ] || [ "$FAILOVER_BACK" = 1 ]; }

hook_env() {
	if protected; then ONODA_PROTECTED=1; else ONODA_PROTECTED=0; fi
	if [ "$ACTIVE" = "$MASTER" ]; then ONODA_PRIMARY=1; else ONODA_PRIMARY=0; fi
	ONODA_PEER=$PEER
	export ONODA_PROTECTED ONODA_PRIMARY ONODA_PEER
}

# Esegue onoda-master o onoda-slave per applicare $ROLE
run_hook() { # script
	last=$(cat "$LIB/role" 2>/dev/null)
	reason=start
	[ -z "$last" ] || [ "$last" = "$ROLE" ] || reason=change
	cause=manual
	[ "$FAILOVER_MODE" != auto ] || cause=failover
	hook_env
	# File e non pipe: un processo lasciato in background non blocca il servizio
	timeout 300 "$1" "$reason" "$cause" >"$RUN/hook.out" 2>&1 </dev/null
	hookrc=$?
	while IFS= read -r l; do log INFO "${1##*/}: $l"; done < "$RUN/hook.out"
	[ "$hookrc" = 0 ] || return 1
	echo "$ROLE" > "$LIB/role"
	echo "$ROLE" > "$RUN/role"
	[ "$reason" = start ] || rm -f "$ALERTED"
	log INFO "${1##*/} $reason: completato"
}

# Attesa durante la quale le modifiche alla configurazione restano efficaci
pause() { # secondi
	end=$(($(date +%s) + $1))
	while [ "$(date +%s)" -lt "$end" ]; do
		check_conf_changed
		sleep 1
	done
}

# Promemoria allo scoccare dell'ora, ogni ALERT_HOURS ore, finche' il master
# e' tale per un failover automatico. $ALERTED contiene l'ora (0-23)
# dell'ultimo avviso: resta su disco, quindi sopravvive ai riavvii
remind() {
	if [ "$FAILOVER_MODE" != auto ] || [ "$ALERT_HOURS" = 0 ]; then
		rm -f "$ALERTED"
		return 0
	fi
	hour=$(date +%H)
	hour=${hour#0}
	lasth=$(cat "$ALERTED" 2>/dev/null)
	if ! is_num "$lasth"; then
		# Il primo avviso lo da' onoda-master
		echo "$hour" > "$ALERTED"
		return 0
	fi
	[ $(((hour - lasth + 24) % 24)) -ge "$ALERT_HOURS" ] || return 0
	echo "$hour" > "$ALERTED"
	text="PROMEMORIA: $HOST e' master per failover automatico"
	[ "$FAILOVER_AT" = 0 ] || text="$text dal $(date -d "@$FAILOVER_AT" '+%d/%m/%Y %H:%M')"
	if protected; then
		text="$text."
	else
		text="$text. Il sistema e' privo di failover: ripristinare $PEER, poi eseguire onodaweb switch per tornare a $PEER oppure onodaweb promote per rendere definitivo $HOST."
	fi
	log AVVISO "$text"
	notify "$text" > "$RUN/notify.out" 2>&1
	while IFS= read -r l; do log INFO "$l"; done < "$RUN/notify.out"
}

# ------------------------------------------------------------------- master ---
master() {
	log INFO "avvio con ruolo MASTER"
	BLOCKED=0
	while :; do
		check_conf_changed
		sync_conf				# a) e b)
		remind
		if [ "$(applied)" = MASTER ] && nginx_running; then
			clear_note start
			sleep "$(ms2s "$INTERVAL")"
		elif master_start; then
			clear_note start
		else
			sleep 1
		fi
	done
}

master_start() {
	if nginx_running; then
		: # gia' in servizio: i controlli c) e d) non hanno senso
	# c)
	elif peer_serving; then
		# Durante uno scambio e' normale per qualche secondo
		BLOCKED=$((BLOCKED + 1))
		[ "$BLOCKED" -ne 1 ] || log INFO "$PEER sta ancora erogando: attendo che ceda il servizio"
		[ "$BLOCKED" -lt 10 ] ||
			note start "$PEER risponde $CODE su $HEALTYURL: servizio gia' attivo, nginx non avviato"
		return 1
	# d)
	elif [ "$CODE" = 000 ] && ! connected; then
		note start "nodo isolato (URL, IP pubblici e gateway non raggiungibili): nginx non avviato"
		return 1
	fi
	BLOCKED=0
	# L'altro nodo puo' aver copiato qui una configurazione piu' recente
	check_conf_changed
	run_hook "$ON_MASTER" && return 0
	note start "$ON_MASTER non riuscito: ruolo non acquisito (verificare anche con: nginx -t)"
	sleep "$(ms2s "$INTERVAL")"
	return 1
}

# -------------------------------------------------------------------- slave ---
slave() {
	log INFO "avvio con ruolo SLAVE, attivo: $ACTIVE"
	protected || log AVVISO "failover automatico sospeso finche' il master non torna $MASTER (onodaweb switch) o $ACTIVE non viene promosso (onodaweb promote)"
	RESTARTED=0
	sync_conf
	slave_yield
	pause "$STARTDELAY"
	while :; do
		check_conf_changed
		sync_conf
		slave_yield
		slave_check
		sleep "$(ms2s "$INTERVAL")"
	done
}

# Applica il ruolo, ma solo se l'altro nodo eroga gia' o e' in grado di farlo:
# uno scambio verso un nodo guasto non deve interrompere il servizio
slave_yield() {
	if nginx_running; then
		if ! probe && ! rsh "$SELF nginx test"; then
			note yield "$PEER non e' in grado di erogare: mantengo attivo nginx"
			return
		fi
		log INFO "cedo il servizio a $PEER"
	elif [ "$(applied)" = SLAVE ]; then
		return
	fi
	if run_hook "$ON_SLAVE"; then clear_note yield; else note yield "$ON_SLAVE non riuscito"; fi
}

slave_check() {
	if healthy; then
		clear_note http "$PEER risponde di nuovo su $HEALTYURL ($CODE)"
		clear_note failover
		RESTARTED=0
		return
	fi
	note http "$PEER non risponde correttamente su $HEALTYURL (codice $CODE)"
	if ! connected; then
		note failover "questo nodo e' isolato: nessuna azione"
		return
	fi

	ssh_up=0
	if peer_ok; then
		ssh_up=1
		# Un solo riavvio per ogni disservizio
		if [ "$RESTARTED" = 0 ]; then
			RESTARTED=1
			log INFO "riavvio nginx su $PEER"
			rsh "$SELF nginx restart" || log ERRORE "riavvio di nginx su $PEER non riuscito"
			sleep 1
			if healthy; then
				clear_note http "servizio ripristinato riavviando nginx su $PEER"
				RESTARTED=0
				return
			fi
		fi
	fi

	if ! protected; then
		note failover "failover automatico sospeso: nessun subentro. Per attivare questo nodo: onodaweb switch force"
		return
	fi
	age=$(($(date +%s) - FAILOVER_AT))
	if [ "$age" -ge 0 ] && [ "$age" -lt "$FAILOVER_HOLD" ]; then
		note failover "ultimo failover troppo recente: attendo FAILOVER_HOLD (${FAILOVER_HOLD}s)"
		return
	fi
	if ! nginx -t >/dev/null 2>&1; then
		note failover "failover annullato: configurazione nginx locale non valida (nginx -t)"
		return
	fi
	# Una modifica manuale appena fatta ha la precedenza
	check_conf_changed
	failover
}

failover() {
	log INFO "FAILOVER: $HOST subentra a $PEER"
	conf_set "ACTIVE=$HOST" "FAILOVER_AT=$(date +%s)" FAILOVER_MODE=auto || die "impossibile aggiornare $CONF"

	if [ "$ssh_up" = 1 ]; then
		# La copia deve precedere il riavvio: altrimenti l'altro nodo
		# rileggerebbe la vecchia configurazione e riavvierebbe nginx
		if push_conf; then
			rsh "$SELF service restart" || log ERRORE "riavvio di onodaweb su $PEER non riuscito"
		else
			log ERRORE "copia della configurazione su $PEER non riuscita"
		fi
	else
		log ERRORE "$PEER non raggiungibile via ssh: potrebbe essere ancora attivo"
	fi

	# Riparte come master: controlli e onoda-master
	reexec
}

# ------------------------------------------------------------------- avvisi ---
# L'esito va su stdout: a video, oppure nel log se chiamato da onoda-master
notify() { # testo
	nrc=0
	if [ -n "$TELEGRAM_TOKEN" ] && [ -n "$TELEGRAM_CHATID" ]; then
		# Il token passa da stdin per non comparire nell'elenco dei processi
		out=$(printf 'url = "%s/bot%s/sendMessage"\n' "${TELEGRAM_API:-https://api.telegram.org}" "$TELEGRAM_TOKEN" |
			curl -s -K - --max-time 10 --retry 2 \
				--data-urlencode "chat_id=$TELEGRAM_CHATID" --data-urlencode "text=$1" 2>&1)
		case $out in
			*'"ok":true'*|*'"ok": true'*) echo "avviso Telegram inviato" ;;
			*) echo "ERRORE: avviso Telegram non inviato: ${out:-nessuna risposta}"; nrc=1 ;;
		esac
	fi
	if [ -n "$MAILTO" ]; then
		if ! command -v mail >/dev/null; then
			echo "ERRORE: avviso mail non inviato: comando mail non presente"; nrc=1
		elif echo "$1" | timeout 30 mail -s "onodaweb: $HOST" "$MAILTO"; then
			echo "avviso mail consegnato al sistema per $MAILTO"
		else
			echo "ERRORE: avviso mail non inviato"; nrc=1
		fi
	fi
	return $nrc
}

# ---------------------------------------------------------- comando "switch" ---
fail() { echo "ERRORE: $*" >&2; exit 1; }
cmd_init() {
	[ "$(id -u)" = 0 ] || fail "eseguire come root"
	why=$(conf_check "$CONF") || fail "$CONF non valido: $why"
	svc status onodaweb || fail "il servizio onodaweb non e' in esecuzione su $HOST"
	apply_conf
	ROLE=-
}
aligned() {
	rsh "cat $CONF" > "$RUN/cmd.conf"
	cmp -s "$CONF" "$RUN/cmd.conf"
}
check_peer() {
	rsh "$SELF service status" || fail "il servizio onodaweb non e' in esecuzione su $PEER"
	aligned || fail "le configurazioni dei due nodi non sono allineate: riprovare fra qualche secondo"
}

switch_roles() {
	cmd_init
	if [ "$ACTIVE" = "$HOST" ]; then new=$PEER; else new=$HOST; fi

	if [ "${1:-}" = force ]; then
		[ "$new" = "$HOST" ] || fail "$HOST e' gia' il nodo attivo"
		nginx -t >/dev/null 2>&1 || fail "configurazione nginx non valida su $HOST"
		! healthy || fail "$PEER sta erogando regolarmente: usare switch senza force"
		swap_to "$new"
	fi
	peer_ok || fail "$PEER non raggiungibile via ssh: scambio annullato (se e' guasto, su $HOST: onodaweb switch force)"
	check_peer
	if [ "$new" = "$HOST" ]; then nginx -t >/dev/null 2>&1; else rsh "$SELF nginx test"; fi ||
		fail "configurazione nginx non valida su $new: scambio annullato"
	swap_to "$new"
}

swap_to() { # nodo
	echo "Scambio: da $ACTIVE a $new"
	log INFO "scambio richiesto da riga di comando: da $ACTIVE a $new"
	conf_set "ACTIVE=$new" "VERSION=$((VERSION + 1))" FAILOVER_MODE=manual || fail "impossibile aggiornare $CONF"
	svc restart onodaweb

	n=0
	while [ "$n" -lt 60 ]; do
		sleep 1
		n=$((n + 1))
		if [ "$new" = "$HOST" ]; then
			nginx_running && ! probe && { echo "Completato: attivo $new"; exit 0; }
		else
			! nginx_running && probe && { echo "Completato: attivo $new"; exit 0; }
		fi
	done
	fail "scambio non completato dopo ${n}s: vedere $LOG sui due nodi"
}

# --------------------------------------------------------- comando "promote" ---
# Il nodo subentrato diventa quello principale (MASTER) e l'altro il secondario:
# cessano i promemoria e il failover automatico torna attivo, a parti invertite
promote() {
	cmd_init
	[ "$ACTIVE" = "$HOST" ] || fail "$HOST non e' il nodo attivo: eseguire promote su $PEER"
	[ "$MASTER" != "$HOST" ] || fail "$HOST e' gia' il nodo principale"
	nginx_running || fail "nginx non e' attivo su $HOST"
	# L'altro nodo deve esserci: diventa la destinazione della copia e quello
	# che subentra in caso di guasto
	peer_ok || fail "$PEER non raggiungibile via ssh: ripristinarlo prima di promuovere $HOST (per sospendere solo i promemoria: FAILOVER_MODE=manual in $CONF)"
	check_peer
	rsh "$SELF nginx test" || fail "configurazione nginx non valida su $PEER: non potrebbe subentrare"

	log INFO "promozione a nodo principale richiesta da riga di comando"
	conf_set "MASTER=$HOST" "SLAVE=$PEER" "ACTIVE=$HOST" FAILOVER_MODE=manual "VERSION=$((VERSION + 1))" ||
		fail "impossibile aggiornare $CONF"
	apply_conf
	svc restart onodaweb
	n=0
	until aligned; do
		n=$((n + 1))
		[ "$n" -lt 30 ] || fail "$HOST promosso, ma $PEER non ha ricevuto la configurazione: vedere $LOG"
		sleep 1
	done
	echo "$HOST e' il nodo principale, $PEER il secondario"

	# Il ruolo non cambia, quindi il servizio non esegue lo script da solo
	hook_env
	hookrc=0
	timeout 300 "$ON_MASTER" promote manual > "$RUN/promote.out" 2>&1 </dev/null || hookrc=$?
	while IFS= read -r l; do
		echo "$l"
		log INFO "${ON_MASTER##*/}: $l"
	done < "$RUN/promote.out"
	[ "$hookrc" = 0 ] || fail "$ON_MASTER terminato con errore $hookrc"
	echo "Completato"
	exit 0
}

# --------------------------------------------------------------------- main ---
mkdir -p "$RUN" "$LIB"
[ "${1:-}" != switch ] || switch_roles "${2:-}"
[ "${1:-}" != promote ] || promote
case ${1:-} in peer|notify)
	why=$(conf_check "$CONF") || fail "$CONF non valido: $why"
	apply_conf ;;
esac
case ${1:-} in
	peer)
		shift
		case ${1:-} in svc|nginx) ;; *) fail "uso: $0 peer svc|nginx ..." ;; esac
		rsh "$SELF $*"; exit ;;
	notify)
		[ -n "${2:-}" ] || fail "uso: $0 notify TESTO"
		notify "$2"; exit ;;
esac
load_conf
if [ "$ROLE" = MASTER ]; then master; else slave; fi
ONODAWEB_EOF
}

write_conf() { sed \
	-e "s|^MASTER=.*|MASTER=${O_MASTER:-a}|" \
	-e "s|^SLAVE=.*|SLAVE=${O_SLAVE:-b}|" \
	-e "s|^HEALTYURL=.*|HEALTYURL='${O_URL:-http://c}'|" <<'ONODAWEB_EOF'
# /etc/onodaweb.conf - configurazione del servizio onodaweb (sintassi shell)
# Si puo' modificare su un nodo qualsiasi: il servizio applica la modifica,
# incrementa VERSION se non e' stato fatto a mano e copia il file sull'altro.

# --- Nodi: i valori devono coincidere con l'output di "hostname" -------------
# MASTER = nodo principale, SLAVE = secondario. "onodaweb promote" li scambia
MASTER=a
SLAVE=b
# Nodo che deve erogare: cambiarlo scambia i ruoli. Al failover viene
# riscritto dal servizio.
ACTIVE=$MASTER

# --- Controllo di salute -----------------------------------------------------
# La richiesta va direttamente all'altro nodo, qualunque cosa dica il DNS per
# l'host dell'URL, che serve solo per l'intestazione Host
HEALTYURL=http://c
# Tentativi consecutivi prima di considerare il servizio non disponibile
TRY=5
# Timeout di ogni tentativo (ms, DNS incluso)
TIMEOUT=500
# Pausa fra un tentativo e l'altro (ms): senza, con "connection refused" i
# tentativi si esauriscono in pochi millisecondi
RETRYDELAY=1000
# Intervallo fra i controlli dello slave (ms)
INTERVAL=5000
# Attesa iniziale dello slave (s)
STARTDELAY=30

# Intervallo fra i confronti con la configurazione dell'altro nodo (s)
SYNCINTERVAL=15

# --- Verifica della propria connettivita' (basta un successo) ----------------
TESTURL1=http://connectivitycheck.gstatic.com/generate_204
TESTURL2=http://detectportal.firefox.com/success.txt
TESTIP1=1.1.1.1
TESTIP2=8.8.8.8

# --- Failover ----------------------------------------------------------------
# Secondi minimi fra due failover, contro il ping-pong (0 = disattivato)
FAILOVER_HOLD=300
# 0 = dopo un cambio di master il failover automatico resta sospeso finche' non
# torna attivo il nodo MASTER (onodaweb switch) o quello subentrato non diventa
# il principale (onodaweb promote): i contenuti dell'altro sono superati.
# 1 = automatico in entrambe le direzioni
FAILOVER_BACK=0
# auto = l'attuale master e' subentrato per failover automatico, manual = scambio
# manuale. Lo scrive il servizio; mettere manual per far cessare i promemoria
FAILOVER_MODE=manual
# Epoch dell'ultimo failover, scritto dal servizio: a parita' di VERSION
# prevale il piu' recente. Non modificare a mano.
FAILOVER_AT=0

# --- Avvisi, a ogni cambio di master ------------------------------------------
# Bot Telegram: se uno dei due e' vuoto, nessun messaggio
TELEGRAM_TOKEN=''
TELEGRAM_CHATID=''
# Destinatario della mail, inviata con il comando mail. Vuoto = nessuna mail
MAILTO=root
# Dopo un failover automatico ripete l'avviso ogni tot ore, allo scoccare
# dell'ora, fino al ripristino manuale (1-23, 0 = mai)
ALERT_HOURS=4

VERSION=1
ONODAWEB_EOF
}

write_on_master() { cat <<'ONODAWEB_EOF'
#!/bin/sh
# onoda-master - eseguito da onodaweb quando questo nodo assume il ruolo MASTER
#
# $1 = change  il ruolo e' cambiato: il nodo era SLAVE
#      start   ruolo invariato: boot, oppure nginx trovato fermo
#      promote il nodo, gia' MASTER, e' diventato quello principale
# $2 = failover  ruolo ottenuto per failover automatico
#      manual    ruolo assegnato a mano (comando switch o configurazione)
#
# Variabili: ONODA_PEER       hostname dell'altro nodo
#            ONODA_PRIMARY    1 = questo e' il nodo principale
#            ONODA_PROTECTED  1 = se questo nodo cade, l'altro subentra da solo
#
# Regole:
# - puo' essere eseguito piu' volte di seguito: ogni istruzione deve poter
#   essere ripetuta senza danni;
# - uscita diversa da 0 = ruolo non acquisito: onodaweb riprova;
# - avviare i programmi residenti come servizi di sistema, non direttamente:
#   altrimenti possono chiudersi quando onodaweb viene riavviato;
# - cio' che viene stampato finisce in /var/log/onodaweb;
# - dopo 5 minuti lo script viene interrotto.
#
# Comandi utili, validi sia su Alpine sia su Debian:
#   onodaweb svc AZIONE SERVIZIO        su questo nodo
#   onodaweb peer svc AZIONE SERVIZIO   sull'altro nodo, via ssh
#   onodaweb notify "TESTO"             Telegram e mail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

onodaweb nginx start || exit 1

# pure-ftpd e lsyncd devono girare su un solo nodo: prima si fermano sull'altro
# via ssh (se non e' raggiungibile, pazienza), poi si avviano qui.
# Vale al boot (start), al cambio di ruolo (change) e con promote.
# PER ORA E' TUTTO DISATTIVATO, qui e in onoda-slave: per attivarlo togliere il
# # iniziale dalle righe "onodaweb", in entrambi gli script e su entrambi i nodi.

#onodaweb peer svc stop pure-ftpd
#onodaweb svc start pure-ftpd || echo "ERRORE: pure-ftpd non avviato"

# lsyncd parte solo sul nodo principale (MASTER in /etc/onodaweb.conf): dal
# secondario copierebbe al contrario. ATTENZIONE: cancella sull'altro nodo cio'
# che qui manca:
# - prima di "onodaweb switch" riallineare i contenuti del nodo principale;
# - "onodaweb promote" fa sostituire i contenuti dell'altro nodo con questi.
#onodaweb peer svc stop lsyncd
#[ "$ONODA_PRIMARY" != 1 ] || onodaweb svc start lsyncd || echo "ERRORE: lsyncd non avviato"

# --- altre istruzioni ---

if [ "$1" = promote ]; then
	onodaweb notify "$(hostname) promosso a nodo principale. Il failover automatico verso $ONODA_PEER e' attivo."
fi

# Avviso, a ogni cambio di master
if [ "$1" = change ]; then
	host=$(hostname)
	if [ "$2" = failover ]; then
		msg="FAILOVER: $ONODA_PEER non risponde. Nuovo master operativo: $host."
	else
		msg="Scambio manuale. Nuovo master operativo: $host."
	fi
	if [ "$2" = failover ]; then
		msg="$msg Il sistema e' privo di failover: serve il ripristino manuale."
	elif [ "$ONODA_PROTECTED" != 1 ]; then
		msg="$msg Il failover automatico e' sospeso finche' il master non torna $ONODA_PEER."
	elif onodaweb peer nginx test; then
		msg="$msg Il failover automatico verso $ONODA_PEER e' attivo."
	else
		msg="$msg $ONODA_PEER non e' pronto a subentrare: niente failover finche' non viene ripristinato."
	fi
	onodaweb notify "$msg"
fi

exit 0
ONODAWEB_EOF
}

write_on_slave() { cat <<'ONODAWEB_EOF'
#!/bin/sh
# onoda-slave - eseguito da onodaweb quando questo nodo assume il ruolo SLAVE
#
# $1 = change  il ruolo e' cambiato: il nodo era MASTER
#      start   ruolo invariato: boot, oppure nginx trovato attivo
#
# Valgono le stesse regole di onoda-master.

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Prima di tutto: un ex master che rientra non deve sovrascrivere i contenuti
# del nodo attivo. L'altro nodo ci prova via ssh, ma non se questo era spento
# PER ORA DISATTIVATO: attivare insieme alle righe di onoda-master
#onodaweb svc stop lsyncd
#onodaweb svc stop pure-ftpd

onodaweb nginx stop || exit 1

# --- altre istruzioni ---

exit 0
ONODAWEB_EOF
}

write_openrc() { cat <<'ONODAWEB_EOF'
#!/sbin/openrc-run
# /etc/init.d/onodaweb

name="onodaweb"
description="Failover di nginx fra due nodi"
command="/usr/local/sbin/onodaweb"
# Residente: supervise-daemon lo riavvia se termina in modo anomalo.
# Fermarlo non ferma nginx
supervisor="supervise-daemon"
pidfile="/run/onodaweb.pid"
respawn_delay=5
respawn_max=0

depend() {
	need net
	use dns
	after firewall sshd chronyd ntpd
}
ONODAWEB_EOF
}

write_systemd() { cat <<'ONODAWEB_EOF'
[Unit]
Description=Failover di nginx fra due nodi
Wants=network-online.target
After=network-online.target nss-lookup.target ssh.service

[Service]
# Residente. Fermarlo non ferma nginx
ExecStart=/usr/local/sbin/onodaweb
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
ONODAWEB_EOF
}

# Parametri aggiunti a una configurazione creata da una versione precedente
write_conf_new() { cat <<'ONODAWEB_EOF'

# 0 = dopo un cambio di master il failover automatico resta sospeso finche' non
# torna attivo il nodo MASTER (onodaweb switch) o quello subentrato non diventa
# il principale (onodaweb promote): i contenuti dell'altro sono superati.
# 1 = automatico in entrambe le direzioni
FAILOVER_BACK=0
# auto = l'attuale master e' subentrato per failover automatico, manual = scambio
# manuale. Lo scrive il servizio; mettere manual per far cessare i promemoria
FAILOVER_MODE=manual

# --- Avvisi, a ogni cambio di master ------------------------------------------
# Bot Telegram: se uno dei due e' vuoto, nessun messaggio
TELEGRAM_TOKEN=''
TELEGRAM_CHATID=''
# Destinatario della mail, inviata con il comando mail. Vuoto = nessuna mail
MAILTO=root
# Dopo un failover automatico ripete l'avviso ogni tot ore, allo scoccare
# dell'ora, fino al ripristino manuale (1-23, 0 = mai)
ALERT_HOURS=4
ONODAWEB_EOF
}

# Scrittura atomica: il programma puo' essere in esecuzione
put() { # funzione destinazione permessi
	"$1" > "$2.new" && chmod "$3" "$2.new" && mv "$2.new" "$2" || die "scrittura di $2 non riuscita"
	ok "$2"
}

if [ -n "$EXTRACT" ]; then
	mkdir -p "$EXTRACT" || die "impossibile creare $EXTRACT"
	put write_daemon  "$EXTRACT/onodaweb" 755
	put write_on_master "$EXTRACT/onoda-master" 755
	put write_on_slave "$EXTRACT/onoda-slave" 755
	put write_conf    "$EXTRACT/onodaweb.conf" 600
	put write_openrc  "$EXTRACT/onodaweb.initd" 755
	put write_systemd "$EXTRACT/onodaweb.service" 644
	exit 0
fi

# ------------------------------------------------------------------ sistema ---
[ "$(id -u)" = 0 ] || die "eseguire come root"
[ -r /etc/os-release ] || die "/etc/os-release mancante: sistema non riconosciuto"
OS_IDS=$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}")
OS_NAME=$(. /etc/os-release; echo "${PRETTY_NAME:-$ID}")
case " $OS_IDS " in
	*" alpine "*)
		OS=alpine
		have rc-service || die "OpenRC non presente" ;;
	*" debian "*)
		OS=debian
		[ -d /run/systemd/system ] || die "systemd non e' il sistema di init attivo" ;;
	*) die "sistema non supportato: $OS_NAME (previsti Alpine e Debian)" ;;
esac
echo "Sistema: $OS_NAME ($OS)"

# --------------------------------------------------------------- dipendenze ---
echo "Dipendenze"
NEW_NGINX=0
pkgs=
need() { have "$1" || pkgs="$pkgs $2"; } # comando pacchetto
need curl curl
need nginx nginx
if [ "$OS" = alpine ]; then
	need ssh openssh-client
else
	need ssh openssh-client
	need ip iproute2
	need ping iputils-ping
	need cmp diffutils
	need hostname hostname
fi
have nginx || NEW_NGINX=1
if [ -n "$pkgs" ]; then
	echo "  installo:$pkgs"
	# $pkgs senza virgolette: elenco di pacchetti
	if [ "$OS" = alpine ]; then
		apk add --no-cache $pkgs || die "installazione non riuscita"
	else
		apt-get update -q || warn "apt-get update non riuscito"
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q $pkgs || die "installazione non riuscita"
	fi
fi
# Comando mail per gli avvisi. Se non si installa, il resto funziona comunque
C_MAILTO=root
if [ -r /etc/onodaweb.conf ]; then
	C_MAILTO=$(unset MAILTO; . /etc/onodaweb.conf >/dev/null 2>&1; echo "${MAILTO-root}")
fi
if [ -n "$C_MAILTO" ] && ! have mail; then
	if [ "$OS" = alpine ]; then
		echo "  installo: mailx"
		apk add --no-cache mailx || warn "installazione di mailx non riuscita"
	else
		# Se manca un server di posta, apt aggiunge quello predefinito
		echo "  installo: bsd-mailx"
		[ -n "$pkgs" ] || apt-get update -q || warn "apt-get update non riuscito"
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends bsd-mailx ||
			warn "installazione di bsd-mailx non riuscita"
	fi
fi
miss=
for c in curl ssh nginx awk cmp cksum timeout ping ip hostname; do have "$c" || miss="$miss $c"; done
[ -z "$miss" ] || die "comandi mancanti:$miss"
ok "tutte presenti"

# ------------------------------------------------------------ installazione ---
echo "Installazione"
# Aggiornamento: il servizio gia' in esecuzione va fermato con il vecchio
# script di init e riavviato alla fine. nginx resta attivo
if [ "$OS" = alpine ]; then
	[ -e /etc/init.d/onodaweb ] && rc-service onodaweb status >/dev/null 2>&1 &&
		rc-service onodaweb stop >/dev/null 2>&1 && START=1
else
	systemctl is-active --quiet onodaweb 2>/dev/null && systemctl stop onodaweb && START=1
fi
[ "$START" = 0 ] || [ ! -e /usr/local/sbin/onodaweb ] || ok "aggiornamento della versione esistente"
mkdir -p /usr/local/sbin
put write_daemon /usr/local/sbin/onodaweb 755
# Nome usato dalle versioni precedenti
if [ -f /etc/onodaweb ]; then
	if [ -e /etc/onodaweb.conf ]; then
		warn "/etc/onodaweb non e' piu' usato: vale /etc/onodaweb.conf"
	else
		mv /etc/onodaweb /etc/onodaweb.conf || die "impossibile rinominare /etc/onodaweb"
		ok "/etc/onodaweb rinominato in /etc/onodaweb.conf"
	fi
fi
if [ -e /etc/onodaweb.conf ]; then
	warn "/etc/onodaweb.conf esiste gia': valori conservati"
	if ! grep -q '^[[:space:]]*TELEGRAM_TOKEN=' /etc/onodaweb.conf; then
		write_conf_new >> /etc/onodaweb.conf
		ok "/etc/onodaweb.conf: aggiunti i parametri di failover e avvisi"
	fi
else
	# Senza stato, un file nuovo non passa per una modifica manuale: se l'altro
	# nodo ha gia' una configurazione piu' recente, prevale quella
	rm -f /var/lib/onodaweb/state
	put write_conf /etc/onodaweb.conf 600
fi
# Script dei ruoli: sono da personalizzare, quindi non si sovrascrivono
# Eccezione: quelli identici a una versione distribuita in precedenza
KNOWN=" 2146819093:1018 342837141:479 1355402317:2835 940749177:2584 4092138542:602 997225439:3208 2068776023:671 "
for r in master slave; do
	f=/usr/local/sbin/onoda-$r
	if [ ! -e "$f" ]; then
		put "write_on_$r" "$f" 755
	elif "write_on_$r" | cmp -s - "$f"; then
		ok "$f"
	elif case $KNOWN in *" $(cksum < "$f" | tr ' ' :) "*) true ;; *) false ;; esac; then
		put "write_on_$r" "$f" 755
	else
		put "write_on_$r" "$f.new" 644
		warn "$f modificato a mano: lasciato intatto, versione nuova in $f.new"
	fi
done
touch /var/log/onodaweb && chmod 640 /var/log/onodaweb

if [ "$OS" = alpine ]; then
	put write_openrc /etc/init.d/onodaweb 755
	for l in /etc/runlevels/*/nginx; do
		[ -e "$l" ] || continue
		l=$(basename "$(dirname "$l")")
		rc-update del nginx "$l" >/dev/null && warn "nginx tolto dall'avvio automatico ($l)"
	done
	[ -e /etc/runlevels/default/onodaweb ] ||
		rc-update add onodaweb default >/dev/null || die "rc-update non riuscito"
else
	put write_systemd /etc/systemd/system/onodaweb.service 644
	systemctl daemon-reload || die "systemctl daemon-reload non riuscito"
	if systemctl is-enabled --quiet nginx 2>/dev/null; then
		systemctl disable nginx >/dev/null 2>&1 && warn "nginx tolto dall'avvio automatico"
	fi
	# Su Debian il pacchetto avvia nginx appena installato
	[ "$NEW_NGINX" = 0 ] || systemctl stop nginx
	systemctl enable onodaweb >/dev/null 2>&1 || die "systemctl enable non riuscito"
fi
ok "onodaweb abilitato al boot"

# ---------------------------------------------------------------- verifiche ---
echo "Verifiche"
sh -n /etc/onodaweb.conf || die "errore di sintassi in /etc/onodaweb.conf"
. /etc/onodaweb.conf
HOST=$(hostname)
PEER=
case $HOST in
	"$MASTER") PEER=$SLAVE ;;
	"$SLAVE")  PEER=$MASTER ;;
	*) bad "hostname '$HOST' diverso sia da MASTER ($MASTER) sia da SLAVE ($SLAVE): correggere /etc/onodaweb.conf" ;;
esac
if [ -n "$PEER" ]; then
	ok "nodo $HOST, controparte $PEER"
	# accept-new registra la chiave host al primo contatto: al boot nessuno
	# potrebbe confermarla
	r=$(timeout 30 ssh -n -o BatchMode=yes -o ConnectTimeout=5 \
		-o StrictHostKeyChecking=accept-new "root@$PEER" \
		'hostname; test -x /usr/local/sbin/onodaweb && echo si')
	case $r in
		'') bad "ssh verso root@$PEER non riuscito" ;;
		"$PEER"*) ok "ssh verso root@$PEER"
			case $r in *si) ;; *) warn "onodaweb non ancora installato su $PEER" ;; esac ;;
		*) bad "root@$PEER risponde con un altro hostname: $r" ;;
	esac
fi
if r=$(nginx -t 2>&1); then ok "configurazione nginx"; else bad "configurazione nginx non valida:
$r"; fi
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$HEALTYURL")
if [ "${code:-000}" = 000 ]; then warn "$HEALTYURL non risponde (normale se nginx e' fermo su entrambi)"
else ok "$HEALTYURL risponde $code"; fi
if [ -n "${MAILTO-root}" ]; then
	if ! have mail; then
		warn "comando mail assente: nessun avviso via mail"
	elif ! have sendmail; then
		warn "nessun server di posta (sendmail): le mail non partiranno"
	else
		ok "comando mail"
		# Il sendmail di BusyBox consegna solo a un server SMTP
		case $(readlink -f "$(command -v sendmail)") in
			*busybox*) warn "sendmail e' quello di BusyBox: serve un server SMTP su questo nodo (es. postfix), altrimenti le mail non partono" ;;
		esac
	fi
fi
[ -n "$TELEGRAM_TOKEN" ] && [ -n "$TELEGRAM_CHATID" ] ||
	warn "TELEGRAM_TOKEN o TELEGRAM_CHATID vuoti: nessun avviso Telegram"
for s in pure-ftpd lsyncd; do
	if [ "$OS" = alpine ]; then
		ls /etc/runlevels/*/"$s" >/dev/null 2>&1 || continue
		cmd="rc-update del $s"
	else
		systemctl is-enabled --quiet "$s" 2>/dev/null || continue
		cmd="systemctl disable $s"
	fi
	warn "$s parte da solo al boot, prima di conoscere il ruolo del nodo. Consigliato: $cmd"
done
ntp=0
if [ "$OS" = alpine ]; then
	ls /etc/runlevels/*/chronyd /etc/runlevels/*/ntpd /etc/runlevels/*/openntpd 2>/dev/null | grep -q . && ntp=1
else
	[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] && ntp=1
fi
if [ "$ntp" = 1 ]; then ok "sincronizzazione oraria"
else warn "sincronizzazione oraria non rilevata: FAILOVER_AT richiede orologi allineati"; fi

[ "$ERR" = 0 ] || die "installato, ma correggere i problemi indicati prima di avviare il servizio"
if [ "$START" = 1 ]; then
	/usr/local/sbin/onodaweb service restart || die "avvio di onodaweb non riuscito"
	echo "Completato: servizio avviato (log: /var/log/onodaweb)"
	echo "Scambio dei ruoli: onodaweb switch. Dopo un failover, per rendere definitivo il nuovo master: onodaweb promote"
else
	echo "Completato. Avvio: /usr/local/sbin/onodaweb service restart (log: /var/log/onodaweb)"
fi

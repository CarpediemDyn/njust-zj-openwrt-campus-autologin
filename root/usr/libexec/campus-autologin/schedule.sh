# Weekly windows are evaluated against the router's local wall clock.
schedule_clock() { date '+%Y %w %H:%M %S'; }

schedule_minutes() {
	case "$1" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;; *) return 1;; esac
	local hour=${1%:*} minute=${1#*:}
	echo "$((${hour#0} * 60 + ${minute#0}))"
}

schedule_day() {
	case "$1" in [1-7]) ;; *) return 0;; esac
	local day=$((($1 - 1) * 86400))
	printf '%s %s\n' "$((day + from * 60))" "$((day + until * 60))"
}

schedule_rule() {
	local enabled off on from until
	config_get enabled "$1" enabled 0
	[ "$enabled" = 1 ] || return 0
	config_get off "$1" off_time
	config_get on "$1" on_time
	from=$(schedule_minutes "$off") && until=$(schedule_minutes "$on") || return 0
	[ "$from" -ne "$until" ] || return 0
	[ "$until" -gt "$from" ] || until=$((until + 1440))
	config_list_foreach "$1" days schedule_day
}

schedule_read() {
	schedule_remaining=0; schedule_next=0; schedule_clock_state=unsynced
	local year day hm seconds minute now window
	read -r year day hm seconds <<EOF
$(schedule_clock)
EOF
	case "$year:$day:$seconds" in
		[0-9][0-9][0-9][0-9]:[0-6]:[0-5][0-9]) ;;
		*) return 0;;
	esac
	[ "$year" -ge 2025 ] && minute=$(schedule_minutes "$hm") || return 0
	schedule_clock_state=ok
	now=$((((day + 6) % 7) * 86400 + minute * 60 + ${seconds#0}))
	# Merge overlapping and adjacent intervals across the week boundary.
	window=$(config_foreach schedule_rule schedule |
		awk '{ for (week = -1; week <= 1; week++) print $1 + week * 604800, $2 + week * 604800 }' |
		sort -n -k1,1 |
		awk -v now="$now" '
			$2 <= now { next }
			!seen { from = $1; until = $2; seen = 1; next }
			$1 > until { exit }
			$2 > until { until = $2 }
			END {
				if (!seen) print "0 0"
				else if (from > now) print 0, from - now
				else print (until - now >= 604800 ? 86400 : until - now), 0
			}')
	read -r schedule_remaining schedule_next <<EOF
$window
EOF
	return 0
}

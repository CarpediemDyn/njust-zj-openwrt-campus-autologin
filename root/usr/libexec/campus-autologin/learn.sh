# The monitor and control share one learning task. Only its selected worker samples it.
learn_interval=60
learn_duration=86400
learn_threshold=180

learn_read() {
	local file=$1
	[ -s "$file" ] && json_load_file "$file" || return 1
	json_get_var task_id id
	json_get_var task_status status
	json_get_var task_worker worker
	json_get_var task_started started_at
	json_get_var task_deadline deadline
	json_get_var task_start_mono start_uptime
	json_get_var task_online observed_online
	json_get_var task_last_sample last_sample -1
	json_get_var task_offline offline_since
	json_get_var task_candidate offline_time
	json_get_var task_off detected_off_time
	json_get_var task_on detected_on_time
	json_get_var task_finished finished_at
}

learn_write() {
	local file=$1
	json_init
	json_add_string id "$task_id"
	json_add_string status "$task_status"
	json_add_string worker "$task_worker"
	json_add_int started_at "$task_started"
	json_add_int deadline "$task_deadline"
	json_add_int start_uptime "$task_start_mono"
	json_add_int observed_online "$task_online"
	json_add_int last_sample "$task_last_sample"
	json_add_int offline_since "$task_offline"
	json_add_string offline_time "$task_candidate"
	json_add_string detected_off_time "$task_off"
	json_add_string detected_on_time "$task_on"
	json_add_int finished_at "$task_finished"
	json_dump >"$file.new" && mv -f "$file.new" "$file"
}

learn_finish() {
	task_status=$1
	task_finished=$(date +%s)
	mkdir -p "$learn_dir" && chmod 700 "$learn_dir" &&
		learn_write "$learn_dir/learn_result.json" && rm -f "$base/learn.json"
}

learn_expire() {
	local mono=$1
	[ "$mono" -ge "$task_deadline" ] || return 1
	if [ -n "$task_off" ]; then learn_finish no_recovery; else learn_finish no_outage; fi
}

learn_clock_time() {
	local year day hm seconds
	read -r year day hm seconds <<EOF
$(schedule_clock)
EOF
	[ "${#year}" = 4 ] && [ "$year" -ge 2025 ] 2>/dev/null &&
		schedule_minutes "$hm" >/dev/null && printf '%s\n' "$hm"
}

learn_observe() {
	local mono=$1 sample_time=$2 online=$3 recovery_time=$4
	# After a monitoring gap, require a new ONLINE baseline before timing an outage.
	if [ -z "$task_off" ] && [ "$task_last_sample" -ge 0 ] &&
		[ "$((mono - task_last_sample))" -gt "$((learn_interval * 2))" ]; then
		task_online=0; task_offline=-1; task_candidate=
	fi
	task_last_sample=$mono
	if [ "$online" = 1 ]; then
		if [ -n "$task_off" ] && [ -n "$recovery_time" ]; then
			task_on=$recovery_time
			learn_finish completed
			return
		fi
		task_online=1; task_offline=-1; task_candidate=
	elif [ "$task_online" = 1 ] && [ -z "$task_off" ]; then
		if [ -z "$sample_time" ]; then
			task_offline=-1; task_candidate=
		elif [ "$task_offline" = -1 ]; then
			task_offline=$mono; task_candidate=$sample_time
		elif [ "$((mono - task_offline))" -ge "$learn_threshold" ]; then
			task_off=$task_candidate
		fi
	fi
	learn_write "$base/learn.json"
}

learn_rule_save() (
	local group=$1 days=$2 id=$3 staging section candidate key day selected= oldifs changes
	[ -n "$group" ] && [ "${#group}" -le 128 ] || return 2
	case "$group" in
		*[[:cntrl:]]*) return 2;;
		*[![:space:]]*) ;;
		*) return 2;;
	esac
	case "$days" in ''|,*|*,|*,,*|*[!1-7,]*) return 2;; esac
	oldifs=$IFS; IFS=,; set -- $days; IFS=$oldifs
	for day do
		case "$day" in [1-7]) ;; *) return 2;; esac
		case " $selected " in *" $day "*) return 2;; esac
		selected="${selected:+$selected }$day"
	done
	learn_read "$learn_dir/learn_result.json" &&
		[ "$task_status" = completed ] && [ "$task_id" = "$id" ] || return 2
	schedule_minutes "$task_off" >/dev/null && schedule_minutes "$task_on" >/dev/null &&
		[ "$task_off" != "$task_on" ] || return 2

	# Never commit unrelated deltas already staged in the shared CLI directory.
	changes=$(uci -q changes campus_autologin) || return 1
	[ -z "$changes" ] || return 2
	staging=$(mktemp -d "$base/.learn-uci.XXXXXX") || return 1
	trap 'rm -f "$staging/campus_autologin"; rmdir "$staging"' EXIT
	learn_uci() { uci -q -t "$staging" "$@"; }
	for candidate in $(learn_uci -X show campus_autologin |
		sed -n 's/^campus_autologin\.\([a-zA-Z0-9_]*\)=schedule$/\1/p'); do
		if [ "$(learn_uci get "campus_autologin.$candidate.name")" = "$group" ]; then
			section=$candidate
			break
		fi
	done
	section=${section:-$(learn_uci add campus_autologin schedule)}
	case "$section" in ''|*[!a-zA-Z0-9_]*) return 1;; esac
	key=campus_autologin.$section
	learn_uci set "$key.name=$group" &&
		learn_uci set "$key.enabled=1" &&
		learn_uci set "$key.off_time=$task_off" &&
		learn_uci set "$key.on_time=$task_on" || return 1
	if learn_uci get "$key.days" >/dev/null; then learn_uci delete "$key.days" || return 1; fi
	for day in $selected; do learn_uci add_list "$key.days=$day" || return 1; done
	learn_uci commit campus_autologin
)

learn_command() (
	local command=$1 mono=$2
	shift 2
	flock -x 7 || return 1
	case "$command" in
	start)
		if learn_read "$base/learn.json"; then
			[ "$mono" -ge "$task_deadline" ] || return 2
			learn_expire "$mono" || return 1
		fi
		task_id=$$-$mono; task_worker=$1; task_started=$(date +%s)
		task_status=running; task_deadline=$((mono + learn_duration)); task_start_mono=$mono
		task_online=0; task_last_sample=-1; task_offline=-1; task_candidate=
		task_off=; task_on=; task_finished=0
		learn_write "$base/learn.json";;
	stop)
		learn_read "$base/learn.json" || return 0
		if [ "$mono" -ge "$task_deadline" ]; then learn_expire "$mono"; else learn_finish stopped; fi;;
	tick|sample)
		learn_read "$base/learn.json" && [ "$task_id" = "$1" ] || return 0
		if [ "$mono" -ge "$task_deadline" ]; then learn_expire "$mono"; return; fi
		if [ "$command" = sample ] && [ "$task_worker" = "$2" ]; then
			learn_observe "$3" "$4" "$5" "$6"
		fi;;
	apply) learn_rule_save "$@";;
	*) return 2;;
	esac
) 7>"$base/learn.lock"

learn_identity() (
	learn_read "$base/learn.json" || return 1
	printf '%s %s %s\n' "$task_id" "$task_worker" "$task_deadline"
)

learn_status() (
	local mono=$1 elapsed=0 remaining=0
	if learn_read "$base/learn.json" && [ "$mono" -ge "$task_deadline" ]; then
		learn_command tick "$mono" "$task_id" || :
	fi
	if learn_read "$base/learn.json" || learn_read "$learn_dir/learn_result.json"; then
		if [ "$task_status" = running ]; then
			elapsed=$((mono - task_start_mono))
			remaining=$((task_deadline - mono))
			[ "$remaining" -ge 0 ] || remaining=0
		fi
		json_init
		json_add_string id "$task_id"
		json_add_string status "$task_status"
		json_add_string worker "$task_worker"
		json_add_int started_at "$task_started"
		json_add_int elapsed "$elapsed"
		json_add_int remaining "$remaining"
		json_add_string detected_off_time "$task_off"
		json_add_string detected_on_time "$task_on"
		json_dump
	else
		printf '{"status":"idle"}\n'
	fi
)

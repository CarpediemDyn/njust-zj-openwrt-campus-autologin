#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
lib=$PWD/root/usr/libexec/campus-autologin

config_foreach() {
	local callback=$1 rule
	[ "$2" = schedule ] || return 0
	for rule in $rules; do "$callback" "$rule"; done
}
config_get() {
	local val=
	case "$2:$3" in
		same:off_time) val=10:00;; same:on_time) val=12:00;;
		night:off_time) val=23:30;; night:on_time) val=06:00;;
		overlap:off_time) val=05:30;; overlap:on_time) val=07:00;;
		touch:off_time) val=07:00;; touch:on_time) val=08:00;;
		disabled:off_time) val=00:00;; disabled:on_time) val=23:59;;
		bad:off_time) val=24:00;; bad:on_time) val=13:00;;
		equal:off_time|equal:on_time) val=09:00;;
		full1:off_time|full2:on_time) val=00:00;;
		full1:on_time|full2:off_time) val=12:00;;
		disabled:enabled) val=0;; *:enabled) val=1;;
	esac
	eval "$1=\$val"
}
config_list_foreach() {
	local day
	case "$1" in
		same|disabled|bad|equal) days='1';;
		night) days='1 7';;
		overlap|touch) days='2';;
		full1|full2) days='1 2 3 4 5 6 7';;
		*) days='';;
	esac
	for day in $days; do "$3" "$day"; done
}

expect_schedule() {
	rules=$2; clock=$3
	schedule_read
	if [ "$schedule_clock_state/$schedule_remaining/$schedule_next" != "$4" ]; then
		echo "$1 expected $4, got $schedule_clock_state/$schedule_remaining/$schedule_next"
		exit 1
	fi
	printf '%s OK\n' "$1"
}

. "$lib/schedule.sh"
schedule_clock() { printf '%s\n' "$clock"; }
expect_schedule same_day_start same '2026 1 10:00 00' 'ok/7200/0'
expect_schedule same_day_end same '2026 1 12:00 00' 'ok/0/597600'
expect_schedule next_start_seconds same '2026 1 09:59 47' 'ok/0/13'
expect_schedule monday_evening night '2026 1 23:30 00' 'ok/23400/0'
expect_schedule tuesday_morning night '2026 2 05:59 43' 'ok/17/0'
expect_schedule tuesday_end night '2026 2 06:00 00' 'ok/0/495000'
expect_schedule sunday_rollover night '2026 1 00:00 00' 'ok/21600/0'
expect_schedule union_overlaps_and_touches 'night overlap touch' '2026 2 05:00 00' 'ok/10800/0'
expect_schedule disabled_invalid_equal 'disabled bad equal' '2026 1 10:00 00' 'ok/0/0'
expect_schedule unsynchronized_clock same '1970 1 10:00 00' 'unsynced/0/0'
expect_schedule full_week 'full1 full2' '2026 1 12:00 00' 'ok/86400/0'

echo 'ALL schedule FIXTURES PASSED'

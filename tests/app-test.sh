#!/bin/bash
# Runs inside the core image (make test-app): starts the Redfish app with stub scripts and checks
# the answers that depend on a script's exit code or on what the device reports.
set -u
cd /opt/fakefish; d=custom_scripts; t=/tmp/t; mkdir -p $t; fails=0
stub() { printf '#!/bin/bash\n%s\n' "$2" > "$d/$1.sh"; chmod +x "$d/$1.sh"; }
gate='[ "$BMC_PASSWORD" = good ] || exit 3'
stub status        "$gate; echo On"
stub poweron       "$gate"
stub mountcd       "$gate; echo device-name.iso > $t/media"
stub unmountcd     "$gate; rm -f $t/media"
stub mediastatus   "$gate; [ -f $t/broken ] && exit 1; cat $t/media 2>/dev/null; exit 0"
start() { python3 -u fakefish.py --tls-mode disabled -r 192.0.2.1 -p "$1" >"$t/app-$1.log" 2>&1 & 
  for i in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$1/redfish/v1/" && return; sleep 0.2; done; }
start 9000; FAKEFISH_MEDIA_STATE=memory start 9001
req() { # port, password, method, path, [json]  -> prints "<status> <body>"
  curl -s -u "admin:$2" -X "$3" ${5:+-H 'Content-Type: application/json' -d "$5"} -w '\n%{http_code}' "http://127.0.0.1:$1$4" | tr -d '\n ' | sed -E 's/(.*)([0-9]{3})$/\2 \1/'; }
is() { # description, wanted regex, actual
  if [[ "$3" =~ $2 ]]; then echo "ok    $1"; else echo "FAIL  $1: got ${3:0:160}"; fails=$((fails + 1)); fi; }
cd=/redfish/v1/Managers/1/VirtualMedia/Cd; sys=/redfish/v1/Systems/1; rst=$sys/Actions/ComputerSystem.Reset
is "power state with the right password"           '^200 .*"PowerState":"On"' "$(req 9000 good GET $sys)"
is "a rejected password is 401, not 503"           '^401 '                    "$(req 9000 bad GET $sys)"
is "401 from a power action"                       '^401 '                    "$(req 9000 bad POST $rst '{"ResetType":"On"}')"
is "401 from insert media"                         '^401 '                    "$(req 9000 bad POST $cd/Actions/VirtualMedia.InsertMedia '{"Image":"http://192.0.2.9/a.iso"}')"
is "401 from reading the media state"              '^401 '                    "$(req 9000 bad GET $cd)"
is "nothing attached"                              '^200 .*"Inserted":false'  "$(req 9000 good GET $cd)"
echo left-on-device.iso > $t/media
is "media attached outside FakeFish is reported"   '^200 .*"Image":"left-on-device.iso".*"Inserted":true' "$(req 9000 good GET $cd)"
is "memory mode ignores the device"                '^200 .*"Inserted":false'  "$(req 9001 good GET $cd)"
is "insert"                                        '^204 '                    "$(req 9000 good POST $cd/Actions/VirtualMedia.InsertMedia '{"Image":"http://192.0.2.9/a.iso"}')"
is "after an insert the caller's URL is reported"  '^200 .*"Image":"http://192.0.2.9/a.iso".*"Inserted":true' "$(req 9000 good GET $cd)"
touch $t/broken
is "a failing media read falls back to memory"     '^200 .*"Image":"http://192.0.2.9/a.iso".*"Inserted":true' "$(req 9000 good GET $cd)"
rm $t/broken $t/media
is "media removed on the device is noticed"        '^200 .*"Image":"".*"Inserted":false' "$(req 9000 good GET $cd)"
is "eject"                                         '^204 '                    "$(req 9000 good POST $cd/Actions/VirtualMedia.EjectMedia '{}')"
raw() { # method, path, extra curl args...  -> status only
  local m=$1 p=$2; shift 2; curl -s -o /dev/null -w '%{http_code}' -X "$m" "$@" "http://127.0.0.1:9000$p"; }
is "an undecodable Authorization header is 401"    '^401$' "$(raw GET $sys -H 'Authorization: Basic !!!not-base64!!!')"
is "a header without a colon is 401"               '^401$' "$(raw GET $sys -H "Authorization: Basic $(printf nocolon | base64)")"
is "insert without a JSON body is 400"             '^400$' "$(raw POST $cd/Actions/VirtualMedia.InsertMedia -u admin:good)"
is "insert with a broken JSON body is 400"         '^400$' "$(raw POST $cd/Actions/VirtualMedia.InsertMedia -u admin:good -H 'Content-Type: application/json' -d '{oops')"
kill %1 %2 2>/dev/null
echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; tail -20 $t/app-9000.log; exit 1; }

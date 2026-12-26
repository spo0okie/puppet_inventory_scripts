#!/bin/bash
lib_version="1.3.1nix"

. /usr/local/etc/inventory/priv.conf.sh


if ! echo "$apihost" | egrep -q "^http"; then
    apihost="http://$apihost"
fi


PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin:/root/bin

writeln() {
    now=`date +"%F %T"`
    echo $*
    echo $now $* >> $logfile
}

#Interface exclusions:
#lo - localhost
#dockerX - docker ip (host internal network)
#br-9d72c9b879d7 - docker bridge (host internal network)
#veth04fc547@if16 - docker virtual ethernet (host internal network)
#lxc6779013a923c@if113340 - создаются создаются LXC (Linux Containers) или LXD (менеджером LXC) - игнорируем и адреса и МАКи
#cilium_* - k8s Cilium плагин управления сетью
#ovs-system - xen open vswitch
#xenbr1 - xen bridge - МАКи не ищем, а адреса ищем
#xapi1 - xen api - МАКи не ищем, а адреса ищем
#vif1.0 - xen virtual - МАКи не ищем, а адреса ищем
#(lo|docker[0-9]+|br-[0-9a-f]{10,}|veth[0-9a-f]{6,}@if[0-9]+|ovs\-|xenbr[0-9]+|xapi[0-9]+|vif[0-9]+\.[0-9]+|lxc[0-da-f]{10,}@if[0-9]+|cilium_)

getIPlist() {
	#для вывода в 1 строку используется ip -o : проверялось на RHEL5. Ниже не проверялось
    #ip -f inet addr | grep inet | grep -v '127.0.0.1' | sed 's/^\s*//' | cut -d' ' -f2 | cut -d'/' -f1
	ip -o -f inet addr | grep -E -v '^[0-9]+: (lo|docker[0-9]+|br-[0-9a-f]{10,}|veth[0-9a-f]{6,}@if[0-9]+|ovs\-|lxc.+@if[0-9]+|cilium_)' | sed 's/\s\{1,\}/ /g' | cut -d' ' -f4
}

getMAClist() {
	#ip -f inet link | grep link | grep -v 'loopback' | sed 's/^\s*//' | cut -d' ' -f2 | uniq
	ip -o -f inet link | grep -E -v '^[0-9]+: (lo|docker[0-9]+|br-[0-9a-f]{10,}|veth[0-9a-f]{6,}@if[0-9]+|ovs\-|xenbr[0-9]+|xapi[0-9]+|vif[0-9]+\.[0-9]+|lxc.+@if[0-9]+|cilium_)' | sed 's/\s\{1,\}/ /g' | cut -d\\ -f2 | cut -d' ' -f3
}

# Кодируем байты по RFC 3986. Большие отпечатки передаём в awk через stdin.
urlencode() {
    # Дополнительный перевод строки завершает последнюю запись даже у пустой строки.
    printf '%s\n' "$1" | LC_ALL=C awk '
        BEGIN {
            for (i = 1; i < 256; i++) {
                c = sprintf("%c", i)
                encoded[c] = (c ~ /^[-_.~A-Za-z0-9]$/) ? c : sprintf("%%%02X", i)
            }
        }
        NR > 1 { printf "%%0A" }
        {
            for (i = 1; i <= length($0); i++)
                printf "%s", encoded[substr($0, i, 1)]
        }
    '
}

_test_urlencode() {
  local fname=urlencode
  local auml=$'\xC3\xA4' # ä = %C3%A4
  local euro=$'\xE2\x82\xAC' # € = %E2%82%AC
  local tick=$'\x60' # ` = %60
  local backtick=$'\xC2\xB4' # ´ = %C2%B4
  local input="a:/b c?d=e&f#g-+-;-,-@-\$-!-*-'-(-)-#-$tick-$backtick-$auml-$euro"
  # note: we expect uppercase hex codes from %02X format string
  local expected="a%3A%2Fb%20c%3Fd%3De%26f%23g-%2B-%3B-%2C-%40-%24-%21-%2A-%27-%28-%29-%23-%60-%C2%B4-%C3%A4-%E2%82%AC" # also encode ;,/?:@&=+$!*'()#
  #local expected="a:/b%20c?d=e&f#g-+-;-,-@-\$-!-*-'-(-)-#-%60-%C2%B4-%C3%A4-%E2%82%AC" # dont encode ;,/?:@&=+$!*'()#
  local actual="$($fname "$input")"
  if [[ "$actual" != "$expected" ]]; then
    echo "error in $fname"
    # debug
    echo "input: $input"
    echo "input hex:"; echo -n "$input" | hexdump -v -e '/1 "%02X"' | sed 's/\(..\)/\\x\1/g'; echo
    echo "input hexdump:"; echo -n "$input" | hexdump -C
    printf "actual:   "; echo "$actual"
    printf "expected: "; echo "$expected"
    exit 1
  fi
}
_test_urlencode

#читает сохраненный ID записи в БД инвентаризации.
#пусто, если файла нет или в нем не число
readCompId() {
	[ -f "$comp_id_file" ] || return 0
	head -n 1 "$comp_id_file" | tr -d ' \t\r\n' | grep -E '^[1-9][0-9]*$'
}

#сохраняет ID записи в БД для следующих запусков
saveCompId() {
	comp_id_dir=`dirname "$comp_id_file"`
	[ -d "$comp_id_dir" ] || mkdir -p "$comp_id_dir"
	echo "$1" > "$comp_id_file"
}

#вытаскивает ID записи из ответа сервера.
#сервер отдает модель в JSON, где id идет первым полем, поэтому берем первое совпадение
#(остальные *_id не подходят под шаблон - перед id стоит кавычка)
respCompId() {
	[ -f "$respfile" ] || return 0
	tr -d ' \t\r\n' < "$respfile" | grep -o '"id":[0-9]\{1,\}' | head -n 1 | cut -d: -f2
}

# Готовим форму и отдельно измеряем запрос до получения ответа.
updRecord() {
    local started_ms curl_exit
    writeln "data gathered:"
    writeln "domain_id=$domain_id"
    writeln "name=$comp"
    writeln "os=$os"
    writeln "raw_hw=$hw"
    writeln "ignore_hw=${virtual:-0}"
    writeln "raw_soft=$sw"
    writeln "raw_version=$lib_version"
    writeln "ip=$ip"
    writeln "mac=$mac"
    url="$apihost/web/api/comps/push"

	#ID своей записи в БД: если он есть, сервер обновит именно ее, а не будет искать по имени.
	#именно это позволяет пережить переименование хоста, не наплодив клонов
	compid=`readCompId`
	writeln "saved comp id=${compid:-<none>}"

    writeln "preparing POST data ..."
    started_ms=$(date +%s%3N)
	#передача данных в виде аргументов вызывает ошибку argument list too long при большом количестве ПО
    #поддержка --data-urlencode добавилась только в curl 7.18, а в Centos 5 используется 7.15
	{
        echo -n "name=$(urlencode "$comp")"
        echo -n "&os=$(urlencode "$os")"
        echo -n "&raw_hw=$(urlencode "$hw")"
        echo -n "&ignore_hw=${virtual:-0}"
        echo -n "&raw_soft=$(urlencode "$sw")"
        echo -n "&raw_version=$(urlencode "$lib_version")"
        echo -n "&ip=$(urlencode "$ip")"
        echo -n "&mac=$(urlencode "$mac")"
		#если сохраненной записи в БД уже нет, сервер сам откатится на поиск по имени и создание новой
        [ -n "$compid" ] && echo -n "&id=$compid"
    } > "$datafile"
    writeln "POST prepared in $(($(date +%s%3N) - started_ms)) ms"

    writeln "sending data ..."
    writeln curl -X POST $url
    started_ms=$(date +%s%3N)

	#тело ответа нужно отдельно от лога: из него забирается ID записи
    http_code=`curl -X POST \
        -vs \
        --insecure \
        -H 'accept: application/json' \
		--data @"$datafile" \
        -o "$respfile" \
        -w '%{http_code}' \
        $url 2>> $logfile`
    curl_exit=$?
    writeln "curl exit=$curl_exit http=$http_code elapsed=$(($(date +%s%3N) - started_ms)) ms"
    cat "$respfile" >> $logfile
    echo >> $logfile

    newid=`respCompId`
    if [ -n "$newid" ]; then
        writeln "comp id in database=$newid"
        saveCompId "$newid"
    else
        writeln "WARNING: no comp id in server response"
    fi
}

if [ -z "$logfile" ]; then
    logfile=/var/log/inventory.log
fi

if [ -z "$comp_id_file" ]; then
    comp_id_file=/var/lib/inventory/comp.id
fi

datafile='/var/log/inventory.data'
respfile='/var/log/inventory.response'

writeln script started ---------------------------

writeln "detecting OS ..."
os=`lsb_release -a 2>/dev/null| grep Description | cut -d ":" -f2 | sed  's/^\s*//'`
writeln "complete."

writeln "detecting IP address list ..."
ip=`getIPlist`
writeln "complete."

writeln "detecting MAC address list ..."
mac=`getMAClist`
writeln "complete."

writeln "detecting FQDN ..."
if [ "$thinstation" == "1" ]; then
	macuuid=`echo $mac|tr -d " \t\n:"`
	comp="${thindomain:-WORKGROUP}\\${thinhostname:-thinPC}-${macuuid:6:6}"
else
	comp=`hostname -f | tr [:upper:] [:lower:]`
fi
writeln "complete: $comp"


writeln "detecting hardware ..."
if [ "$virtual" -eq "1" ]; then
    hw=`/usr/local/etc/inventory/fn.hwjson.sh virtual`
else
    hw=`/usr/local/etc/inventory/fn.hwjson.sh`
fi

writeln "detecting software ..."
# При сбое запроса не отправляем неполный отпечаток.
if ! sw=$(/usr/local/etc/inventory/fn.swjson.sh); then
    writeln "ERROR: software inventory failed"
    exit 1
fi

writeln "complete."

updRecord

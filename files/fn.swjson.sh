#!/bin/bash

set -o pipefail

# Служебные разделители позволяют сохранить табуляции и переводы строк в метаданных.
fieldSeparator=$'\x1f'
recordSeparator=$'\x1e'

# Выводим издателя, имя и полную версию установленного пакета отдельными полями.
getSwRaw() {
    if command -v dpkg-query >/dev/null; then
        dpkg-query -W -f='${Status}'"$fieldSeparator"'${Maintainer}'"$fieldSeparator"'${Package}'"$fieldSeparator"'${Version}'"$recordSeparator" |
            awk -v FS="$fieldSeparator" -v RS="$recordSeparator" '
                # Последнее слово в Status — фактическое состояние, в том числе для hold.
                $1 ~ / installed$/ {printf "%s%s%s%s%s%s", $2, FS, $3, FS, $4, RS}
            '
    elif command -v rpm >/dev/null; then
        rpm -qa --queryformat "%{VENDOR}$fieldSeparator%{NAME}$fieldSeparator%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE}$recordSeparator"
    else
        printf 'Reviakin labs%sNo DPKG or RPM found%s' "$fieldSeparator" "$recordSeparator"
    fi
}

source /etc/os-release

# Запись об ОС остаётся последней и сохраняет прежние поля.
{
    getSwRaw || exit 1
    printf '%s%s%s%s' "$ID" "$fieldSeparator" "$PRETTY_NAME" "$recordSeparator"
} | LC_ALL=C awk -v FS="$fieldSeparator" -v RS="$recordSeparator" '
BEGIN {
    for (i = 0; i < 32; i++) escapes[sprintf("%c", i)] = sprintf("\\u%04x", i)
    escapes["\\"] = "\\\\"
    escapes["\""] = "\\\""
}

# Экранируем кавычки, обратные косые черты и управляющие байты, сохраняя UTF-8.
function escape(value,    i, char, result) {
    for (i = 1; i <= length(value); i++) {
        char = substr(value, i, 1)
        result = result ((char in escapes) ? escapes[char] : char)
    }
    return result
}

{
    printf "%s{\"publisher\":\"%s\",\"name\":\"%s\"", separator, escape($1), escape($2)
    if (NF == 3) printf ",\"version\":\"%s\"", escape($3)
    printf "}"
    separator = ",\n"
}
END { print "" }'

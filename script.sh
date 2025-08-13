#!/bin/bash

set -x

readonly IMAP_SERVER="imap.mail.ru"
readonly IMAP_PORT="993"
readonly SMTP_SERVER="smtp.mail.ru"
readonly SMTP_PORT="465"
readonly IMAP_LOGIN
readonly SMTP_LOGIN
readonly PASSWORD
readonly EMAIL="lintian_sbrf@mail.ru"
readonly TEMP_LOG="/tmp/distr_check.log"

UNSEEN_IDS=""

f_check_credentials() {
    if [[ -n "${IMAP_LOGIN}" && -n "${SMTP_LOGIN}" && -n "${PASSWORD}" ]]; then
        return 0
    fi

    local result="Не указаны реквизиты"

    if [[ -z "${IMAP_LOGIN}" ]]; then
        result+=" IMAP_LOGIN"
    fi
    if [[ -z "${SMTP_LOGIN}" ]]; then
        result+=" SMTP_LOGIN"
    fi
    if [[ -z "${PASSWORD}" ]]; then
        result+=" PASSWORD"
    fi

    echo "${result}"
    exit 1
}

f_get_unseen() {
    UNSEEN_IDS="$(
        {
            echo "A001 LOGIN \"${IMAP_LOGIN}\" \"${PASSWORD}\""
            echo "A002 SELECT INBOX"
            echo "A003 SEARCH UNSEEN"
            echo "A004 LOGOUT"
        } \
            | openssl \
                s_client \
                -connect "${IMAP_SERVER}:${IMAP_PORT}" \
                -crlf \
                -quiet 2>/dev/null \
            | awk '/\* SEARCH/ {sub(/\r/, "", $3); print $3}'
    )"
}

f_get_raw_email() {
    local msg_id="$1"
    
    {
        echo "A001 LOGIN \"${IMAP_LOGIN}\" \"${PASSWORD}\""
        echo "A002 SELECT INBOX"
        echo "A003 FETCH \"${msg_id}\" BODY.PEEK[]"
        echo "A004 LOGOUT"
    } \
        | openssl \
            s_client \
            -connect "${IMAP_SERVER}:${IMAP_PORT}" \
            -crlf \
            -quiet 2> /dev/null
}

f_delete_message() {
    local msg_id="$1"
    
    {
        echo "A001 LOGIN \"${IMAP_LOGIN}\" \"${PASSWORD}\""
        echo "A002 SELECT INBOX"
        echo "A003 STORE ${msg_id} +FLAGS (\Deleted)"
        echo "A004 EXPUNGE"
        echo "A005 LOGOUT"
    } \
        | openssl \
            s_client \
            -connect "${IMAP_SERVER}:${IMAP_PORT}" \
            -crlf \
            -quiet 2> /dev/null
}

f_extract_url() {
    local raw_email="$1"
    
    # 1. Объединяем все строки, удаляя переносы и знаки = (Quoted-Printable)
    local normalized=$(echo "$raw_email" | tr -d '\r' | sed ':a;N;s/=\n//;ba')
    
    # 2. Извлекаем URL с явным указанием .deb в пути
    local url=$(echo "$normalized" | grep -oP 'https?://[^\s<>"]+\.deb(\?[^\s<>"]*)?' | head -n1)
    
    # 3. Если не нашли, пытаемся найти URL, который заканчивается на .deb с возможным разрывом
    if [[ -z "$url" ]]; then
        url=$(echo "$normalized" | grep -oP 'https?://[^\s<>"]+(?==\.deb)' | head -n1)
        [[ -n "$url" ]] && url="${url}.deb"
    fi
    
    # 4. Если URL все еще не найден, используем расширенный поиск
    if [[ -z "$url" ]]; then
        url=$(echo "$normalized" | grep -oP 'https?://[^\s<>"]+/[^\s<>"/]+\.deb' | head -n1)
    fi
    
    # 5. Удаляем возможные мусорные символы в конце
    url=$(echo "$url" | sed 's/[^a-zA-Z0-9\/:.-]$//')
    
    # 6. Проверяем, что URL действительно содержит .deb
    if [[ "$url" =~ \.deb($|[^a-zA-Z0-9]) ]]; then
        echo "$url"
        return 0
    else
        return 1
    fi
}

f_check_deb_url() {
    local url="$1"
    [[ "$url" =~ \.deb$ ]]
}

f_download_deb() {
    local url="$1"
    local deb_file=$(basename "$url")
    
    wget -q "$url"
    echo "$deb_file"
}

f_check_lintian() {
    local deb_package="$1"
    bash /usr/bin/check_deb_install_sigma.sh --terminal "$deb_package" > "$TEMP_LOG" 2>&1
}

f_get_sender() {
    local msg_id="$1"
    local raw_email="$2"

    echo "${raw_email}" \
        | grep -A1 '^From:' \
        | sed ':a;N;s/\n =/= /;ba' \
        | grep -oP '<[^>]+>' \
        | tr -d '<>'
}

f_get_subject() {
    local msg_id="$1"
    local raw_email="$2"

    echo "${raw_email}" | grep -oP 'Subject: \K.*'
}

f_send_email() {
    local to="$1"
    local subject="$2"
    local body="$3"
    local auth_token=$(echo -ne "\0${SMTP_LOGIN}\0${PASSWORD}" | base64 -w0)
    local message

    # Формируем корректное письмо с правильными заголовками
    message=$(cat <<EOF
From: ${EMAIL}
To: ${to}
Subject: ${subject}
Content-Type: text/plain; charset=UTF-8

${body}
.
EOF
    )

    # Отправка через openssl с таймаутом
    timeout 30 openssl s_client \
        -connect "${SMTP_SERVER}:${SMTP_PORT}" \
        -crlf \
        -ign_eof <<EOF
EHLO $(hostname)
AUTH PLAIN ${auth_token}
MAIL FROM:<${EMAIL}>
RCPT TO:<${to}>
DATA
${message}
QUIT
EOF
}

f_process_email() {
    local msg_id="$1"
    local endl=$'\n'

    local raw_email
    raw_email="$(f_get_raw_email "${msg_id}")"

    local url
    url="$(f_extract_url "${raw_email}")"
    echo "Found URL: ${url}${endl}"

    if [[ -z "$url" ]]; then
        echo "No URL found in email"
        f_delete_message "${msg_id}"
        return
    fi

    if ! f_check_deb_url "$url"; then
        echo "URL doesn't point to a .deb file${endl}"
        local sender
        sender="$(f_get_sender "${msg_id}" "${raw_email}")"
        local subject
        subject="$(f_get_subject "${msg_id}" "${raw_email}")"
        f_send_email "${sender}" "Re: ${subject}" "Вы передали файл не расширением deb"
        f_delete_message "${msg_id}"
        return
    fi

    echo "Downloading .deb package from ${url}${endl}"
    local deb_file
    deb_file="$(f_download_deb "${url}")"

    if [[ ! -s "$deb_file" ]]; then
        echo "Failed to download .deb package${endl}"
        local sender
        sender="$(f_get_sender "${msg_id}" "${raw_email}")"
        local subject
        subject="$(f_get_subject "${msg_id}" "${raw_email}")"
        f_send_email "${sender}" "Re: ${subject}" "Не удалось загрузить .deb пакет по указанной ссылке"
        f_delete_message "${msg_id}"
        rm -f "$deb_file"
        return
    fi

    echo "Checking .deb package: ${deb_file}${endl}"
    f_check_lintian "${deb_file}"
    rm -f "${deb_file}"

    local sender
    sender="$(f_get_sender "${msg_id}" "${raw_email}")"
    echo "Sender: ${sender}${endl}"

    local subject
    subject="$(f_get_subject "${msg_id}" "${raw_email}")"
    echo "Subject: ${subject}${endl}"

    local report
    report="$(cat "$TEMP_LOG")"
    echo "Report:${endl}${report}${endl}"

    f_send_email "${sender}" "Re: ${subject}" "$report"
    f_delete_message "${msg_id}"
}

main() {
    f_check_credentials
    f_get_unseen
    
    if [[ -z "$UNSEEN_IDS" ]]; then
        echo "No unseen messages found"
        exit 0
    fi

    for msg_id in $UNSEEN_IDS; do
        f_process_email "${msg_id}"
    done
}

main "$@"

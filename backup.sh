#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Backup script for databases and websites
#              Supports multiple backup destinations: local, remote, OSS, COS, S3, etc.

export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin

# Check if user is root
[ "$(id -u)" != "0" ] && { echo "${CFAILURE}Error: You must be root to run this script${CEND}"; exit 1; }

current_dir=$(dirname "$(readlink -f "$0")")
pushd "${current_dir}/tools" > /dev/null
. ../options.conf
. ../include/color.sh
. ../include/verynginx.sh
[ ! -e "${backup_dir}" ] && mkdir -p "${backup_dir}"
chmod 700 "${backup_dir}" 2>/dev/null

# Set when any individual backup fails, so backup.sh can report failure
# to cron/monitoring instead of always exiting 0
backup_failed=0

# ============================================
# Helper Functions
# ============================================

# Get list of items from comma-separated string
# Usage: get_items "item1,item2,item3"
get_items() {
  echo "$1" | tr ',' ' '
}

# Check if local backup is also configured
# Usage: has_local_backup
has_local_backup() {
  [ -n "$(echo "${backup_destination}" | grep -ow 'local')" ]
}

# Get cloud storage command based on destination type
# Usage: get_cloud_commands destination_type
get_cloud_commands() {
  local dest_type="$1"
  
  case "${dest_type}" in
    oss)
      echo "ossutil cp -f"
      ;;
    cos)
      echo "coscli sync"
      ;;
    upyun)
      echo "upx put"
      ;;
    qiniu)
      echo "qshell rput"
      ;;
    s3)
      echo "aws s3 sync"
      ;;
    dropbox)
      echo "dbxcli put"
      ;;
    *)
      echo ""
      ;;
  esac
}

# Delete old files from cloud storage
# Usage: cloud_delete_old destination_type bucket_name
cloud_delete_old() {
  local dest_type="$1"
  local bucket_name="$2"
  local old_date tmp_list
  old_date=$(date +%F --date="${expired_days} days ago")
  
  case "${dest_type}" in
    oss)
      ossutil rm -rf "oss://${bucket_name}/${old_date}/"
      ;;
    cos)
      coscli rm -rf "cos://${bucket_name}/${old_date}" > /dev/null 2>&1
      ;;
    upyun)
      upx rm -a "${old_date}" > /dev/null 2>&1
      ;;
    qiniu)
      if ! tmp_list=$(mktemp /tmp/lnmp-qiniu.XXXXXX); then
        echo "${CWARNING}Failed to create temporary file for Qiniu cleanup.${CEND}" >&2
        return 1
      fi
      if ! qshell listbucket "${bucket_name}" "/${old_date}" "${tmp_list}" > /dev/null 2>&1; then
        rm -f "${tmp_list}"
        echo "${CWARNING}qshell listbucket failed during old-backup cleanup.${CEND}" >&2
        return 1
      fi
      if ! qshell batchdelete -force "${bucket_name}" "${tmp_list}" > /dev/null 2>&1; then
        rm -f "${tmp_list}"
        echo "${CWARNING}qshell batchdelete failed during old-backup cleanup.${CEND}" >&2
        return 1
      fi
      rm -f "${tmp_list}"
      ;;
    s3)
      aws s3 rm -r "s3://${bucket_name}/${old_date}" > /dev/null 2>&1
      ;;
    dropbox)
      dbxcli rm -f "${old_date}" > /dev/null 2>&1
      ;;
  esac
}

# ============================================
# Database Backup Functions
# ============================================

# Backup database to local storage
# Usage: db_local_backup
db_local_backup() {
  for D in $(get_items "${db_name}"); do
    ./db_bk.sh "${D}" || backup_failed=1
  done
}

# Backup database to remote server
# Usage: db_remote_backup
db_remote_backup() {
  for D in $(get_items "${db_name}"); do
    # A failed dump must not be queued for transfer
    if ! ./db_bk.sh "${D}"; then
      backup_failed=1
      continue
    fi
    local DB_GREP DB_FILE
    DB_GREP="DB_${D}_$(date +%Y%m%d)"
    DB_FILE=$(command ls -t "${backup_dir}/${DB_GREP}"* 2>/dev/null | head -1 | xargs -r basename)
    echo "file:::${backup_dir}/${DB_FILE} ${backup_dir} push" >> config_backup.txt
    echo "com:::[ -e \"${backup_dir}/${DB_FILE}\" ] && rm -rf ${backup_dir}/DB_${D}_$(date +%Y%m%d --date="${expired_days} days ago")_*.tgz" >> config_backup.txt
  done
}

# Backup database to cloud storage (generic function)
# Usage: db_cloud_backup destination_type bucket_name
db_cloud_backup() {
  local dest_type="$1"
  local bucket_name="$2"
  local upload_cmd
  upload_cmd=$(get_cloud_commands "${dest_type}")
  
  [ -z "${upload_cmd}" ] && return 1
  
  for D in $(get_items "${db_name}"); do
    if ! ./db_bk.sh "${D}"; then
      backup_failed=1
      continue
    fi
    
    local DB_GREP DB_FILE remote_path upload_rc=0
    DB_GREP="DB_${D}_$(date +%Y%m%d)"
    DB_FILE=$(command ls -t "${backup_dir}/${DB_GREP}"* 2>/dev/null | head -1 | xargs -r basename)
    [ -z "${DB_FILE}" ] && { echo "${CFAILURE}No backup file for ${D}, skipping upload${CEND}"; backup_failed=1; continue; }
    remote_path="/$(date +%F)/${DB_FILE}"
    
    # Upload based on cloud type
    case "${dest_type}" in
      oss)
        ossutil cp -f "${backup_dir}/${DB_FILE}" "oss://${bucket_name}${remote_path}"
        ;;
      cos)
        coscli sync "${backup_dir}/${DB_FILE}" "cos://${bucket_name}${remote_path}"
        ;;
      upyun)
        upx put "${backup_dir}/${DB_FILE}" "${remote_path}"
        ;;
      qiniu)
        qshell rput "${bucket_name}" "${remote_path}" "${backup_dir}/${DB_FILE}"
        ;;
      s3)
        aws s3 sync "${backup_dir}/${DB_FILE}" "s3://${bucket_name}${remote_path}"
        ;;
      dropbox)
        dbxcli put "${backup_dir}/${DB_FILE}" "$(date +%F)/${DB_FILE}"
        ;;
    esac
    
    upload_rc=$?
    if [ ${upload_rc} -eq 0 ]; then
      if ! cloud_delete_old "${dest_type}" "${bucket_name}"; then
        echo "${CWARNING}${dest_type} old-backup cleanup failed.${CEND}" >&2
        backup_failed=1
      fi
      ! has_local_backup && rm -f "${backup_dir}/${DB_FILE}"
    else
      # A failed cloud push must not be reported as success: the whole point
      # of backup.sh's non-zero exit is that cron/monitoring can see it. The
      # remote (mabs.sh) path already propagates this; the cloud path was
      # silently dropping it, so a broken ossutil token looked like a green
      # backup run with nothing actually uploaded.
      echo "${CFAILURE}${dest_type} upload failed for ${DB_FILE}${CEND}"
      backup_failed=1
    fi
  done
}

# ============================================
# Website Backup Functions
# ============================================

# Backup website to local storage
# Usage: web_local_backup
web_local_backup() {
  for W in $(get_items "${website_name}"); do
    ./website_bk.sh "${W}" || backup_failed=1
  done
}

# Backup website to remote server
# Usage: web_remote_backup
web_remote_backup() {
  local web_max_mb="${web_archive_max_mb:-1024}"
  local W size_mb Web_GREP Web_FILE
  for W in $(get_items "${website_name}"); do
    size_mb=$(du -sm "${wwwroot_dir}/${W}" 2>/dev/null | awk '{print $1}')
    if [ -n "${size_mb}" ] && [ "${size_mb}" -lt "${web_max_mb}" ]; then
      # Small/medium site: archive it, then push just that archive
      if ! ./website_bk.sh "${W}"; then
        backup_failed=1
        continue
      fi
      Web_GREP="Web_${W}_$(date +%Y%m%d)"
      Web_FILE=$(command ls -t "${backup_dir}/${Web_GREP}"* 2>/dev/null | head -1 | xargs -r basename)
      if [ -n "${Web_FILE}" ]; then
        echo "file:::${backup_dir}/${Web_FILE} ${backup_dir} push" >> config_backup.txt
        echo "com:::[ -e \"${backup_dir}/${Web_FILE}\" ] && rm -rf ${backup_dir}/Web_${W}_$(date +%Y%m%d --date="${expired_days} days ago")_*.tgz" >> config_backup.txt
      else
        # No archive artifact: push this site's own raw directory, NEVER the
        # whole backup dir (which would leak every DB / other-site backup).
        echo "file:::${wwwroot_dir}/${W} ${backup_dir} push" >> config_backup.txt
      fi
    else
      # Large site (or unknown size): push the raw site directory directly
      echo "file:::${wwwroot_dir}/${W} ${backup_dir} push" >> config_backup.txt
    fi
  done
}

# Create website archive file
# Usage: create_web_archive website_name
create_web_archive() {
  local W="$1"
  
  [ ! -e "${wwwroot_dir}/${W}" ] && { echo "[${wwwroot_dir}/${W}] not exist" >&2; return 1; }
  if [ ! -e "${backup_dir}" ] && ! mkdir -p "${backup_dir}"; then
    echo "${CFAILURE}Failed to create backup directory ${backup_dir}${CEND}" >&2
    return 1
  fi
  
  local PUSH_FILE="${backup_dir}/Web_${W}_$(date +%Y%m%d_%H).tgz"
  
  if [ ! -e "${PUSH_FILE}" ]; then
    pushd "${wwwroot_dir}" > /dev/null
    if ! tar czf "${PUSH_FILE}" "./${W}"; then
      popd > /dev/null
      echo "${CFAILURE}Failed to archive website ${W}${CEND}" >&2
      return 1
    fi
    popd > /dev/null
    chmod 600 "${PUSH_FILE}"
  fi
  
  echo "${PUSH_FILE}"
}

# Backup website to cloud storage (generic function)
# Usage: web_cloud_backup destination_type bucket_name
web_cloud_backup() {
  local dest_type="$1"
  local bucket_name="$2"
  
  for W in $(get_items "${website_name}"); do
    local PUSH_FILE
    if ! PUSH_FILE=$(create_web_archive "${W}"); then
      backup_failed=1
      continue
    fi
    
    if [ -z "${PUSH_FILE}" ]; then
      echo "${CFAILURE}No archive path returned for website ${W}${CEND}" >&2
      backup_failed=1
      continue
    fi
    
    local remote_path upload_rc=0
    remote_path="/$(date +%F)/${PUSH_FILE##*/}"
    
    # Upload based on cloud type
    case "${dest_type}" in
      oss)
        ossutil cp -f "${PUSH_FILE}" "oss://${bucket_name}${remote_path}"
        ;;
      cos)
        coscli sync "${PUSH_FILE}" "cos://${bucket_name}${remote_path}"
        ;;
      upyun)
        upx put "${PUSH_FILE}" "${remote_path}"
        ;;
      qiniu)
        qshell rput "${bucket_name}" "${remote_path}" "${PUSH_FILE}"
        ;;
      s3)
        aws s3 sync "${PUSH_FILE}" "s3://${bucket_name}${remote_path}"
        ;;
      dropbox)
        dbxcli put "${PUSH_FILE}" "$(date +%F)/${PUSH_FILE##*/}"
        ;;
    esac
    
    upload_rc=$?
    if [ ${upload_rc} -eq 0 ]; then
      if ! cloud_delete_old "${dest_type}" "${bucket_name}"; then
        echo "${CWARNING}${dest_type} old-backup cleanup failed.${CEND}" >&2
        backup_failed=1
      fi
      ! has_local_backup && rm -f "${PUSH_FILE}"
    else
      echo "${CFAILURE}${dest_type} upload failed for ${PUSH_FILE}${CEND}"
      backup_failed=1
    fi
  done
}

# ============================================
# Main Backup Dispatcher
# ============================================

# Run backup based on destination type
# Usage: run_backup destination_type
run_backup() {
  local DEST="$1"
  
  case "${DEST}" in
    local)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_local_backup
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_local_backup
      ;;
    remote)
      echo "com:::[ ! -e \"${backup_dir}\" ] && mkdir -p ${backup_dir}" > config_backup.txt
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_remote_backup
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_remote_backup
      ./mabs.sh -c config_backup.txt -T -1 | tee -a mabs.log
      # mabs.sh now exits non-zero when a remote push fails or a remote is
      # unreachable; without checking PIPESTATUS[0], tee would mask that and a
      # failed offsite backup would be reported as a success.
      if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        echo "${CWARNING}Remote backup push had failures - see mabs.log, ${current_dir}/tools/logs/ and ${current_dir}/tools/ipnologin.txt${CEND}"
        backup_failed=1
      fi
      ;;
    oss)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup oss "${oss_bucket}"
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup oss "${oss_bucket}"
      ;;
    cos)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup cos "${cos_bucket}"
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup cos "${cos_bucket}"
      ;;
    upyun)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup upyun ""
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup upyun ""
      ;;
    qiniu)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup qiniu "${qiniu_bucket}"
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup qiniu "${qiniu_bucket}"
      ;;
    s3)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup s3 "${s3_bucket}"
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup s3 "${s3_bucket}"
      ;;
    dropbox)
      [ -n "$(echo "${backup_content}" | grep -ow 'db')" ] && db_cloud_backup dropbox ""
      [ -n "$(echo "${backup_content}" | grep -ow 'web')" ] && web_cloud_backup dropbox ""
      ;;
  esac
}

# ============================================
# Main Execution
# ============================================

# VeryNginx rules/config are user assets and live outside the web/docroot
# backup paths, so snapshot them on every backup run.
if verynginx_is_installed; then
  if vn_backup_path=$(verynginx_backup_configs "${backup_dir}"); then
    echo "${CSUCCESS}VeryNginx config backup: ${vn_backup_path}${CEND}"
  else
    echo "${CFAILURE}VeryNginx config backup failed.${CEND}"
    backup_failed=1
  fi
fi

for DEST in $(get_items "${backup_destination}"); do
  run_backup "${DEST}"
done

if [ ${backup_failed} -ne 0 ]; then
  echo "${CFAILURE}One or more backups failed, check ${backup_dir}/db.log and ${backup_dir}/web.log${CEND}"
  exit 1
fi
exit 0

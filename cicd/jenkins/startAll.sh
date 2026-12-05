#!/bin/bash
# 批量启动应用服务
APP_DIR="${APP_DIR:-/opt/webapps}"
APPS=()
if [ -f "$APP_DIR/.service-order.conf" ]; then
  source "$APP_DIR/.service-order.conf"
  APPS=("${SERVICE_DEPENDENCY_ORDER[@]}")
else
  while IFS= read -r dir; do APPS+=("$(basename "$dir")"); done < <(find "$APP_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | sort)
fi
for app in "${APPS[@]}";
do
  if [ ! -d "$APP_DIR/$app" ];then
     echo "$APP_DIR/$app not exist!"
     continue
  fi
  if [ `ps -ef|grep -F -- "$APP_DIR/$app/"|grep -v grep |wc -l` -gt 0 ];then
     if [ "${1:-}" == "-f" ];then
       "$APP_DIR/$app/bin/stop.sh"
     else
        echo "$app is running..."
        continue
     fi
  fi
  start_script="$APP_DIR/$app/bin/start.sh"
  [ -f "$start_script" ] || start_script="$APP_DIR/$app/bin/startup.sh"
  "$start_script"
done 

#for dir in `ls $APP_DIR`
#do
#  echo "$dir"
#done

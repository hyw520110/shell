# 18 字段元数据格式，与 parse_tool_data 保持一致：
#   id,name,pkg,type,reserved,conf,pypi,cmd,vcheck,desc,category,file,check,order,sort_key,group,cat_title,form
# 分类、分类标题与客户端形态全部由目录结构推导：
#   conf/tools/01-agent-AI客户端/01-cli-终端/codex.json
#     -> category=agent, cat_title=AI客户端, form=cli
#   conf/tools/08-utility-工具组件/httpx.json
#     -> category=utility, cat_title=工具组件, form=""
def clean: (. // "") | tostring | gsub("[\r\n\t]+"; " ");
def fallback($v): if . == "" then $v else . end;
inputs |
input_filename as $file |
(if ($file | test("/tools/[0-9][0-9]-[a-z][a-z0-9]*-[^/]+/"))
 then ($file | capture("/tools/(?<num>[0-9][0-9])-(?<key>[a-z][a-z0-9]*)-(?<title>[^/]+)/"))
 else error("非法工具分类路径: " + $file)
 end) as $cat |
(($file | capture("/tools/[^/]+/(?<seg>[^/]+)") | .seg) // "") as $seg |
(if $cat.key == "agent" then
    if ($seg | test("^[0-9][0-9]-[a-z][a-z0-9]*-[^/]+$"))
    then ($seg | capture("^[0-9][0-9]-(?<key>[a-z][a-z0-9]*)-[^/]+$") | .key)
    else error("非法客户端类型目录: " + $file) end
 else "" end) as $form |
($file | split("/")[-1] | sub("[.]json$"; "")) as $file_id |
(.id // $file_id) as $id |
if ($id | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9_-]*$")) then .
else error("非法工具 ID: " + $file) end |
(.name | clean | fallback($id)) as $name |
(.install.methods[0].type | clean | fallback("unknown")) as $type |
(.install.methods[0].command | clean) as $install |
(.commands.start // .id | clean | fallback($id) | [scan("\\S+")][0] // $id) as $cmd |
((.sort_order // .order // 5000) | tostring |
    if test("^[0-9]+$") then tonumber else 5000 end) as $order |
(.sort_key | clean | fallback($name)) as $sort_key |
(if $install == "" then ""
 elif $type == "npm" then
    ($install | sub(".*npm install -g (?<pkg>[^ ]+).*"; "\(.pkg)") |
     split(" ")[0] | sub("--.*"; ""))
 elif $type == "pip" or $type == "pip_official" then
    ($install | sub(".*pip3 install (?<pkg>[^ ]+).*"; "\(.pkg)"))
 elif $type == "brew" then
    ([$install | capture(".*brew install (?<pkg>[^ ]*)").pkg][0] // "")
 else "" end |
 if . == "" and ($type == "npm" or $type == "pip") then $id else . end) as $pkg |
[
 $id, $name, $pkg, $type, "",
 (.config.path | clean | split("$HOME") | join($user_home)), "", $cmd,
 (.commands.version | clean), (.description | clean),
 $cat.key, $file,
 (.install.methods[0].check | if type == "string" then clean else "" end),
 ($order | tostring), $sort_key, (.group | clean),
 $cat.title, $form
] | join($sep) as $line |
[($order | tostring), $sort_key, $file, $line] | join("\t")

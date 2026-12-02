# Validates a deploy.json. Prints one line per problem; prints nothing when
# the config is valid. The format is documented in README.md.

def check(cond; message): if cond then empty else message end;
def relative_path: type == "string" and length > 0 and (startswith("/") | not) and (split("/") | any(. == "..") | not);
def absolute_path: type == "string" and startswith("/") and length > 1 and (endswith("/") | not) and (split("/") | any(. == "..") | not);
# A path inside the repository spelled one way only: no empty, "." or ".." segment.
def plain_relative_path: type == "string" and length > 0 and (split("/") | all(. != "" and . != "." and . != ".."));
def normalized: split("/") | map(select(. != "" and . != ".")) | join("/");
def nonempty_string: type == "string" and length > 0;
def unknown_keys($allowed): keys - $allowed | .[] | "unknown key \"\(.)\"";

def common_keys: ["name", "type", "host", "remote_path", "health_url", "audit_fail_on"];

def check_common:
  check(.name | type == "string" and test("^[a-z0-9][a-z0-9-]*$"); "name: required; lowercase letters, digits and dashes"),
  check(.host | nonempty_string; "host: required; the ssh host to deploy to, e.g. \"sontiac\""),
  check(.remote_path | absolute_path; "remote_path: required; an absolute path on the host, without a trailing slash"),
  check(.health_url | type == "string" and test("^https?://"); "health_url: required; an http(s) URL"),
  check(.audit_fail_on | IN("never", "low", "moderate", "high", "critical");
    "audit_fail_on: required; one of never, low, moderate, high, critical");

def check_process($i):
  if type != "object" then "processes[\($i)]: must be an object"
  else
    (
      unknown_keys(["pm2_name", "port", "working_dir", "build_cmd", "prisma_schema_dir", "migrations", "carry"]),
      check(.pm2_name | nonempty_string; "pm2_name: required; the pm2 process name"),
      check(.port | type == "number" and . == floor and . > 0 and . < 65536; "port: required; the port the process listens on"),
      check(.working_dir | relative_path; "working_dir: required; a path relative to the repo root (\".\" for the root)"),
      check(.build_cmd | nonempty_string; "build_cmd: required; the shell command that builds it"),
      check((has("prisma_schema_dir") | not) or (.prisma_schema_dir | relative_path);
        "prisma_schema_dir: a path relative to the repo root; leave it out when there is no prisma"),
      check((has("migrations") | not) or (.migrations | IN("online", "offline"));
        "migrations: \"online\" (the default) or \"offline\""),
      check((.migrations // "online") != "offline" or has("prisma_schema_dir");
        "migrations: \"offline\" needs prisma_schema_dir (it is the prisma migrations that run in the pause)"),
      check((has("carry") | not) or (.carry | type == "array" and all(.[]; plain_relative_path));
        "carry: paths relative to working_dir, without \".\", \"..\" or empty segments, e.g. [\".next/cache/images\"]")
    ) | "processes[\($i)]: \(.)"
  end;

# One offline process makes the whole app a paused release: all its processes stop and start
# together around one database backup, so every prisma process must agree on one database.
# The backup is built from that directory's .env, which must be the shared one every release uses.
def check_offline_processes:
  [.processes[] | objects] as $procs
  | (.shared // []) as $shared
  | if $procs | any(.migrations == "offline") then
      check($procs | all((has("prisma_schema_dir") | not) or .migrations == "offline");
        "processes: when one process has migrations \"offline\", every process with a prisma_schema_dir must too"),
      check([$procs[] | select(has("prisma_schema_dir")) | .prisma_schema_dir] | unique | length <= 1;
        "processes: offline migrations support one prisma_schema_dir (one database); these processes name several"),
      ([$procs[] | select(.migrations == "offline") | .prisma_schema_dir | strings | select(relative_path)
        | (normalized | if . == "" then ".env" else . + "/.env" end)] | unique | .[]
        | . as $env
        | check($shared | type != "array" or any(.[]; . == $env);
            "shared: must list \"\($env)\": offline migrations back up the database that .env names"))
    else empty end;

# Files and directories that live outside the releases (settings, data the app writes) and are
# linked into each one. Paths relative to the repository root; the commit must not track them.
def check_shared:
  if (.shared | type) != "array" then "shared: required; the untracked files and directories every release links to, e.g. [\".env\"] ([] for none)"
  else
    (.shared | to_entries[] | .key as $i | .value
      | check(plain_relative_path; "shared[\($i)]: a path relative to the repo root, without \".\", \"..\" or empty segments")),
    check(.shared | length == (unique | length); "shared: the same path is listed twice"),
    check([.shared[] | strings] as $s | all($s[]; . as $a | all($s[]; . == $a or (startswith($a + "/") | not)));
      "shared: a path inside another shared path; list the outer one only")
  end;

# Caches each release copies from the live one before it starts (processes[].carry), relative to the
# repository root. Only checked once each is a valid path; bin/deploy computes the same list.
def carry_paths: [.processes[] | objects | .working_dir as $w | (.carry // [])[] | "\($w)/\(.)" | normalized];
def overlap($a; $b): $a == $b or ($a | startswith($b + "/")) or ($b | startswith($a + "/"));

def check_carry:
  if [.processes[] | objects | select(has("carry")) | (.working_dir | relative_path) and (.carry | type == "array" and all(.[]; plain_relative_path))] | all then
    carry_paths as $carry
    | ([.shared | arrays | .[] | strings] as $shared
       | $carry[] | . as $c | $shared[] | select(overlap($c; .))
       | "processes: carry \"\($c)\" overlaps the shared path \"\(.)\"; a shared path is linked into every release already"),
      check([range($carry | length) as $i | range($i + 1; $carry | length) as $j | overlap($carry[$i]; $carry[$j])] | any | not;
        "processes: two carry paths are the same or one is inside the other")
  else empty end;

def check_node_app:
  unknown_keys(common_keys + ["processes", "shared"]),
  check_shared,
  check(.processes | type == "array" and length > 0; "processes: required; a non-empty array"),
  (if .processes | type == "array" then
     (.processes | to_entries[] | .key as $i | .value | check_process($i)),
     check(.processes | (map(objects | .pm2_name) | unique | length) == (map(objects) | length);
       "processes: pm2_name values must be unique"),
     check_offline_processes,
     check_carry
   else empty end);

def check_static_site:
  unknown_keys(common_keys + ["working_dir", "build_cmd", "dist_dir"]),
  check(.working_dir | relative_path; "working_dir: required; a path relative to the repo root (\".\" for the root)"),
  check(.build_cmd | nonempty_string; "build_cmd: required; the shell command that builds the site"),
  check(.dist_dir | relative_path; "dist_dir: required; the build output, relative to working_dir");

if type != "object" then "the top level must be an object"
elif .type == "node-app" then check_common, check_node_app
elif .type == "static-site" then check_common, check_static_site
else "type: required; \"node-app\" or \"static-site\""
end

# --slurpfile must contain exactly one complete document.
def document:
  if length == 1 then .[0] else error("expected one document") end;

def distinct_by(f):
  length == (unique_by(f) | length);

def id:
  type == "string" and test("\\A[a-z][a-z0-9_-]{0,63}\\z");

def uid:
  type == "number" and floor == . and . > 0 and . < 4294967295;

def login:
  type == "string" and test("\\A[a-z_][a-z0-9_-]{0,31}\\z");

def display_name:
  type == "string" and utf8bytelength > 0 and utf8bytelength <= 1024
  and (explode | all(.[]; . >= 32 and (. < 127 or . > 159)));

def address:
  type == "string" and test("\\A[a-z0-9._+-]+@[a-z0-9.-]+\\z");

def canonical_root:
  type == "string" and startswith("/") and (split("/")[1:] | all(.[]; length > 0 and . != "." and . != ".."))
  and (explode | all(.[]; . >= 32 and . != 127));

def positive_generation:
  type == "number" and floor == . and . >= 1 and . <= 2147483647;

def pin:
  type == "string" and test("\\A[0-9a-f]{32}\\z");

def app_runtime:
  type == "string" and test("\\Aphp@8\\.[2-5]\\z");

def validate_inputs($en; $obs):
  if $en.version == 1 and $obs.version == 1
     and ($en | (has("tls_renewals") | not) or
          (.tls_renewals | type == "array" and distinct_by([.actor,.site])
           and all(.[]; type == "object" and keys == ["actor","generation","site"]
                   and (.actor | id) and (.site | id) and (.generation | positive_generation))))
     and ([$en.subjects, $en.resources, $obs.identities, $obs.resources, $obs.aliases] | all(type == "array"))
     and ($en.subjects | distinct_by(.id) and distinct_by(.login) and distinct_by(.uid)
          and all(.[]; (.id | id) and (.login | login) and (.uid | uid) and (.role == "operator" or .role == "hosting")))
     and ($obs.identities | distinct_by(.subject) and distinct_by(.login) and distinct_by(.uid))
     and ($en.resources | distinct_by(.id) and distinct_by([.kind, .key])
          and all(.[]; (.id | id) and (.key | display_name) and (.generation | positive_generation) and (.actions | type == "array")
                  and (if .kind == "mailbox" then (.key | address) else true end)
                  and (if (.actions | any(startswith("service."))) then
                         .kind == "stack" and .key == "localhost" and (.actions | index("health.read") != null)
                       else true end)
                  and (if (.actions | index("security.read")) != null then
                         .kind == "stack" and .key == "localhost" and (.actions | index("health.read") != null)
                       else true end)
                  and (if (.actions | index("firewall.review")) != null then
                         .kind == "stack" and .key == "localhost" and (.actions | index("health.read") != null)
                         and (.actions | index("security.read") != null)
                       else true end)
                  and (if (.actions | index("firewall.apply")) != null then
                         .kind == "stack" and .key == "localhost" and (.actions | index("health.read") != null)
                         and (.actions | index("security.read") != null)
                         and (.actions | index("firewall.review") != null)
                       else true end)
                  and (if (.actions | any(. == "site.database.read" or . == "site.database.create" or . == "site.database.rotate" or . == "site.database.delete" or . == "site.database.login.delete" or . == "site.database.export" or . == "site.database.download" or . == "site.database.restore" or . == "site.backup.read" or . == "site.backup.restore" or . == "site.app.deploy")) then
                         .kind == "site" and (.actions | index("site.read") != null) else true end)
                  and (if (.actions | index("site.backup.restore")) != null then
                         .kind == "site" and (.actions | index("site.backup.read") != null) else true end)
                  and ((has("runtimes") | not) or
                    (.kind == "app" and (.runtimes | type == "array" and distinct_by(.) and all(.[]; app_runtime))))
                  and (if .kind == "directory" then
                         (.root | canonical_root) and (.actions | distinct_by(.) and
                             (. - ["files.list","files.download"] | length == 0))
                       else true end)
                  and (if .kind == "app" then
                         (.root | canonical_root)
                         and (.key | test("\\A[^/]+/[a-z][a-z0-9_-]{0,63}\\z"))
                         and (.actions | distinct_by(.) and
                              (. - ["app.read","app.runtime.switch","files.list","files.download"] | length == 0))
                       else true end)
                  and (if (.actions | index("app.runtime.switch")) != null then
                         .kind == "app" and (.actions | index("app.read")) != null else true end)))
     and ($obs.resources | distinct_by(.id) and distinct_by([.kind, .key])
          and all(.[]; (has("incarnation") | not) or
              ((.kind == "mailbox" or .kind == "zone") and (.incarnation | pin))))
     and ($obs.aliases | distinct_by(.address) and all(.[]; (.address | address) and (.target | address)))
  then . else error("invalid or ambiguous inventory inputs") end;

def permitted($kind):
  {stack:(["health.read","security.read","firewall.review","firewall.apply","service.nginx.reload","service.dns.reload","service.dns.start","service.dns.restart","service.dns.stop",
           "service.dns.enable","service.dns.disable","service.fail2ban.start","service.fail2ban.reload",
           "service.fail2ban.install","service.fail2ban.update",
           "service.monit.install","service.monit.update",
           "service.crowdsec.reload", "service.crowdsec.enable", "service.crowdsec.disable",
           "service.crowdsec.install","service.crowdsec.update","service.crowdsec.remove",
           "service.restic.install","service.restic.update","service.restic.remove",
           "service.quota.install","service.quota.update","service.quota.remove",
           "service.imagemagick.install","service.imagemagick.update","service.imagemagick.remove",
           "service.bun.install","service.bun.update","service.bun.remove",
           "service.modsec.detect","service.modsec.enforce","service.modsec.install","service.modsec.update",
           "service.modsec.update-crs","service.modsec.remove","service.modsec.enroll","service.modsec.unenroll"] +
          [("redis","valkey","mariadb","postgres","mongodb","memcached-memcache","memcached-www-data","pureftpd","vsftpd","postfix","dovecot",
            "opendkim","lemper-mail-author","crowdsec","monit") as $runtime | ("start","restart") | "service.\($runtime).\(.)"] +
          [("redis","valkey","mariadb","mongodb","memcached-memcache","memcached-www-data","pureftpd","vsftpd","postfix","dovecot","opendkim","lemper-mail-author","crowdsec","monit","fail2ban") | "service.\(.).stop"] +
          [range(2;6) as $minor | ("start","restart","stop","enable","disable") | "service.php8\($minor).\(.)"]),
   site:["site.read","files.list","files.download","files.write","site.database.read","site.database.create","site.database.rotate","site.database.delete","site.database.login.delete","site.database.export","site.database.download","site.database.restore","site.backup.read","site.backup.restore","site.app.deploy"],
   app:["app.read","app.runtime.switch","files.list","files.download"], directory:["files.list","files.download"],
   mailbox:["mailbox.read","mailbox.password.rotate"], zone:["zone.read","zone.edit"]}[$kind];

def workspace_inode:
  type == "string" and test("\\A[1-9][0-9]{0,19}\\z")
  and (length < 20 or . <= "18446744073709551615");

def writable_site($actions; $obs; $id):
  (($actions | contains(["site.read","files.list","files.download"]))
    and (.root | . != "/public" and endswith("/public"))
    and (.workspace | type == "object" and keys == ["ino","private_ino"]
         and (.ino | workspace_inode) and (.private_ino | workspace_inode) and .ino != .private_ino))
  and ((.root | rtrimstr("/public")) as $workspace
       | all($obs.resources[]; .id == $id or (.root | type != "string")
           or ((.root == $workspace or (.root | startswith($workspace + "/"))
                or (.root as $other | $workspace | startswith(($other | rtrimstr("/")) + "/"))) | not)));

def actor($en; $obs; $subject):
  first($en.subjects[] | select(.id == $subject)) as $a
  | select(any($obs.identities[]; .subject == $a.id and .login == $a.login and .uid == $a.uid))
  | $a;

# A name is a join key only. Require the current resource incarnation and owner
# as well. File access additionally requires the verified root's Unix owner.
def grants($en; $obs; $a):
  INDEX($obs.resources[]; .id) as $current
  | [$en.resources[] | select(.owner == $a.id and (.actions | length > 0)) as $r
   | $current[$r.id] | select(.kind == $r.kind and .key == $r.key and .owner == $a.id)
   | select(if .kind == "stack" then $a.role == "operator" else $a.role == "hosting" end)
   # Offline v1 projections can lack both pins. Live zone observations always
   # carry the independent CLI incarnation and must match the panel enrollment.
   | select(.kind != "zone" or
            ((has("incarnation") or ($r | has("incarnation"))) | not) or
            ((.incarnation | pin) and .incarnation == $r.incarnation))
   | select(if (.kind == "site" or .kind == "app" or .kind == "directory") then
              .root_uid == $a.uid and .root == $r.root and (.root | canonical_root)
            else true end)
   | permitted($r.kind) as $allowed
   | if $allowed == null or ($r.actions - $allowed |
          any(.[]; $r.kind != "stack" or
              (test("\\Aservice[.]postgres-[1-9][0-9]{0,2}-[a-z0-9][a-z0-9_]{0,31}[.](start|restart|stop|disable)\\z") | not))) or
          ($r.actions | distinct_by(.) | not)
     then error("unsupported resource action") else . end
   # A worker bound to this root could also reach the other resource. Withhold
   # file actions until the roots are disjoint or a later worker can isolate it.
   | .root as $root
   | (if $root != null and any($obs.resources[]; .id != $r.id and (.root | type == "string")
                               and (.root == $root or (.root | startswith($root + "/"))
                                    or (.root as $other | $root | startswith(($other | rtrimstr("/")) + "/"))))
      then $r.actions - ["files.list","files.download","files.write"]
      elif ($r.actions | index("files.write")) != null and (writable_site($r.actions; $obs; $r.id) | not)
      then $r.actions - ["files.write"] else $r.actions end)
   | (if ($r.runtimes // [] | length) == 0 then . - ["app.runtime.switch"] else . end)
   | (if index("zone.edit") != null then
        if index("zone.read") == null or ($r.incarnation | pin | not) then error("incomplete zone edit grant")
        elif $current[$r.id].provider != "knot" then . - ["zone.edit"] else . end
      else . end) as $actions
   | select($actions | length > 0)
   | {id:$r.id, kind:$r.kind, name:$r.key, generation:$r.generation, actions:$actions}
     + (if $r.kind == "mailbox" then
          {aliases:[$obs.aliases[] | select(.target == $r.key) | .address] | sort}
          + (if $current[$r.id].incarnation != null then {incarnation:$current[$r.id].incarnation} else {} end)
        elif $r.kind == "zone" and ($r.incarnation | pin) then {incarnation:$r.incarnation}
        else {} end)
     | if (.actions | index("mailbox.password.rotate")) != null and
          ((.actions | index("mailbox.read")) == null or (.incarnation | type != "string"))
       then error("incomplete mailbox rotation grant") else . end]
  | sort_by(.id);

def snapshot($en; $obs; $subject):
  ([actor($en; $obs; $subject)] | if length == 1 then first else error("unverified subject") end) as $a
  | {version:1, subject:$a.id, role:$a.role,
     quota:(if $a.role == "operator" then "inapplicable"
            elif any($obs.identities[]; .subject == $a.id and .quota == "available") then "available"
            else "unavailable" end), grants:grants($en; $obs; $a)};

# Legacy login-to-subject bindings and canonical roots are independently
# reviewed. A candidate may only match an already granted, verified file root.
def review($en; $obs; $rows):
  if ($rows | type == "array" and all(.[]; (.login | display_name) and (.root | type == "string")))
  then . else error("invalid legacy directory map") end
  | [$rows[] as $row
   | [actor($en; $obs; $row.subject) | select(.role == "hosting" and .legacy_login == $row.login and (.legacy_login | display_name))
      | select(([$en.subjects[] | select(.legacy_login == $row.login)] | length) == 1)
      | select(([$obs.resources[] | select(.root == $row.root)] | length) == 1)
      | grants($en; $obs; .)[] | select(.actions | index("files.list")) as $g
      | $obs.resources[] | select(.id == $g.id and .root == $row.root and (.root | type == "string" and startswith("/") and . != "/"))
      | $g.id] as $matches
   | {login:$row.login, root:$row.root}
     + (if ($matches | length) == 1 then {status:"matched", resource:$matches[0]} else {status:"review"} end)];

($enrollments | document) as $en | ($observations | document) as $obs
| validate_inputs($en; $obs)
| if $mode == "inventory" then snapshot($en; $obs; $subject)
  else review($en; $obs; ($mappings | document)) end

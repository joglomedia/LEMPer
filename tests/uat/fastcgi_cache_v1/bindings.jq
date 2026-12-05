# Validate the checked-in pair before using its UIDs, paths and Nginx tokens.
def unique_field(f): map(f) | unique | length == 2;
length == 2 and unique_field(.submit_uid) and unique_field(.zone) and
all(.[]; .version == 1 and (.generation | type == "number" and . == floor and . > 0) and
    (.site_id == "site-a" or .site_id == "site-b") and
    (.submit_uid == 12001 or .submit_uid == 12002) and
    .scheme == "http" and (.canonical_host == "a.cache.test" or .canonical_host == "b.cache.test") and
    (.aliases == [] or .aliases == ["www.a.cache.test"]) and
    (.zone == "CACHE_A" or .zone == "CACHE_B") and
    .cache_root == ("/var/cache/nginx/lemper/" + .site_id) and
    .socket == ("/run/lemper/cache/" + .site_id + ".sock") and
    .journal == ("/var/lib/lemper/cache-jobs/" + .site_id + "/jobs.sqlite") and
    .warm_paths == ["/", "/caf%C3%A9/"]) and
unique_field(.site_id) and unique_field(.canonical_host) and unique_field(.key_format)

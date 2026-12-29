#!/usr/bin/python3
"""Print how many notes the LiveSync database holds as deleted.

LiveSync marks a deleted note with a field, so CouchDB's own count misses it.

  python3 -I count_deletions.py secrets/settings.json
"""
import base64
import json
import sys
import urllib.request

with open(sys.argv[1]) as handle:
    settings = json.load(handle)
login = '%s:%s' % (settings['couchDB_USER'], settings['couchDB_PASSWORD'])
base = '%s/%s' % (settings['couchDB_URI'], settings['couchDB_DBNAME'])


def ask(path, body=None):
    request = urllib.request.Request(base + path, body and json.dumps(body).encode(), {
        'Authorization': 'Basic ' + base64.b64encode(login.encode()).decode(),
        'Content-Type': 'application/json'})
    with urllib.request.urlopen(request, timeout=60) as answer:
        return json.load(answer)


marked = ask('/_find', {'selector': {'deleted': True}, 'fields': ['_id'], 'limit': 100000})['docs']
print(ask('')['doc_del_count'] + len(marked))

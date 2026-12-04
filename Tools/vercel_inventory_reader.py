#!/usr/bin/env python3
"""Read teams, project links and domains using an explicitly supplied token.

Implements the small Vercel executor interface used by RepoMan's inventories.
It never discovers a login, refreshes credentials, links projects or changes them.
"""

import json
import os
import re
import sys
import urllib.parse
import urllib.request

BASE = 'https://api.vercel.com'
IDENTIFIER = re.compile(r'[A-Za-z0-9_-]{1,128}')
PRODUCTION_TEAM = 'tsilvas-projects'
PRODUCTION_TEAM_ID = 'team_eE2Iv7IMqPOx8ZVN2xNfR2f0'
PROJECT_ID = re.compile(r'prj_[A-Za-z0-9]{1,124}')
DEPLOYMENT_ID = re.compile(r'dpl_[A-Za-z0-9]{1,124}')


def require(value):
    if not value:
        raise ValueError('Vercel inventory request or response was rejected.')


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError('Vercel inventory redirect was rejected.')


def request(path, query):
    token = os.environ.get('VERCEL_TOKEN', '')
    require(token and not any(c.isspace() for c in token) and len(token) <= 16384)
    target = BASE + path + ('?' + urllib.parse.urlencode(query) if query else '')
    req = urllib.request.Request(target, headers={'Authorization': 'Bearer ' + token,
                                                  'Accept-Encoding': 'identity'}, method='GET')
    opener = urllib.request.build_opener(NoRedirect())
    with opener.open(req, timeout=20) as response:
        require(response.status == 200)
        raw = response.read(4 * 1024 * 1024 + 1)
        require(len(raw) <= 4 * 1024 * 1024)
    result = json.loads(raw)
    require(isinstance(result, dict) and 'error' not in result)
    return result


def identifier(value):
    require(isinstance(value, str) and IDENTIFIER.fullmatch(value))
    return value


def production_project(row, item, team_id):
    """Project-list metadata only. Never copy values or unrestricted metadata."""
    require(row.get('accountId', team_id) == team_id)
    item['accountId'] = team_id
    root = row.get('rootDirectory')
    if 'rootDirectory' in row and (root is None or (
        isinstance(root, str) and re.fullmatch(r'[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*', root)
        and len(root) <= 256 and not any(part in ('.', '..') for part in root.split('/'))
    )):
        item['rootDirectory'] = root
    if 'link' in row and row['link'] is None:
        item['link'] = None

    def variable(entry):
        require(isinstance(entry, dict))
        name, targets = entry.get('key'), entry.get('target')
        require(isinstance(name, str) and re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]{0,255}', name))
        if isinstance(targets, str):
            targets = [targets]
        require(isinstance(targets, list)
                and all(target in ('production', 'preview', 'development') for target in targets))
        require(len(targets) == len(set(targets)))
        if 'production' not in targets:
            return None
        sanitized = {'key': name, 'target': targets,
                     'scoped': bool(entry.get('gitBranch') or entry.get('customEnvironmentIds'))}
        for field, choices in (
            ('type', ('sensitive', 'encrypted', 'plain', 'system', 'secret')),
            ('visibility', ('config', 'secret')),
        ):
            if entry.get(field) in choices:
                sanitized[field] = entry[field]
        return sanitized

    env = row.get('env')
    if isinstance(env, list) and len(env) <= 1024:
        try:
            item['env'] = [entry for entry in map(variable, env) if entry is not None]
        except ValueError:
            pass

    targets = row.get('targets')
    deployment = targets.get('production') if isinstance(targets, dict) else None
    if isinstance(deployment, dict):
        item['productionTarget'] = production_target(deployment)


def production_target(deployment):
    live = {}
    for key in ('id', 'projectId'):
        value = deployment.get(key)
        if isinstance(value, str) and IDENTIFIER.fullmatch(value):
            live[key] = value
    if deployment.get('readyState') in ('READY', 'BUILDING', 'ERROR', 'CANCELED', 'QUEUED', 'INITIALIZING'):
        live['readyState'] = deployment['readyState']
    assigned = deployment.get('aliasAssigned')
    if type(assigned) is bool:
        live['aliasAssigned'] = assigned
    elif type(assigned) is int and 0 < assigned < 10**14:
        live['aliasAssigned'] = True
    if deployment.get('aliasError') is not None:
        live['aliasAssigned'] = False
    if type(deployment.get('prebuilt')) is bool:
        live['prebuilt'] = deployment['prebuilt']
    created = deployment.get('createdAt', deployment.get('created'))
    if type(created) is int and 0 < created < 10**14:
        live['createdAt'] = created
    meta = deployment.get('meta')
    if isinstance(meta, dict):
        for key, pattern in (
            ('prebuiltCommit', r'(?:[a-f0-9]{40}|[a-f0-9]{64})'),
            ('prebuiltRun', r'[1-9][0-9]{0,17}'),
            ('prebuiltRunAttempt', r'[1-9][0-9]{0,2}'),
        ):
            if isinstance(meta.get(key), str) and re.fullmatch(pattern, meta[key]):
                live[key] = meta[key]
        if 'prebuiltRunAttempt' in meta and 'prebuiltRunAttempt' not in live:
            # Keep malformed attempts distinguishable from deployments that predate the field.
            live['prebuiltRunAttempt'] = ''
    return live


def read_production_deployment(project_id, fetch, expected_user):
    require(PROJECT_ID.fullmatch(project_id))
    inventory = execute(
        ['api', '/v9/projects', '--scope', PRODUCTION_TEAM, '--raw', '--paginate', '--production-metadata'],
        fetch, expected_user,
    )
    matching = [project for project in inventory['projects'] if project['id'] == project_id]
    require(len(matching) == 1 and matching[0]['accountId'] == PRODUCTION_TEAM_ID)
    target = matching[0].get('productionTarget', {})
    deployment_id = target.get('id', '')
    require(DEPLOYMENT_ID.fullmatch(deployment_id) and target.get('projectId', project_id) == project_id
            and target.get('readyState') == 'READY' and target.get('aliasAssigned') is True)
    detail = fetch('/v13/deployments/' + deployment_id, {'teamId': PRODUCTION_TEAM_ID})
    require(detail.get('id') == deployment_id and detail.get('projectId') == project_id
            and detail.get('target') == 'production' and detail.get('ownerId', PRODUCTION_TEAM_ID) == PRODUCTION_TEAM_ID)
    live = production_target(detail)
    require(live.get('readyState') == 'READY' and live.get('aliasAssigned') is True)
    for field in ('prebuilt', 'prebuiltCommit', 'prebuiltRun', 'prebuiltRunAttempt'):
        require(field not in live or field not in target or live[field] == target[field])
    return {'productionTarget': target | live}


def filtered(body, key, production_team=None):
    """Do not forward unrelated account/project data, settings or environment fields."""
    require(isinstance(body.get(key), list) and len(body[key]) <= 4096)
    output = []
    for row in body[key]:
        require(isinstance(row, dict))
        if key == 'teams':
            item = {'id': identifier(row.get('id')), 'slug': identifier(row.get('slug'))}
        elif key == 'projects':
            item = {'id': identifier(row.get('id'))}
            link = row.get('link')
            if link is not None:
                require(isinstance(link, dict) and isinstance(link.get('type'), str)
                        and re.fullmatch(r'[a-z]{1,32}', link['type']))
                item['link'] = {'type': link['type']}
                if link['type'] == 'github':
                    repository = link.get('repo')
                    require(isinstance(repository, str) and repository not in ('.', '..')
                            and re.fullmatch(r'[A-Za-z0-9_.-]{1,100}', repository))
                    item['link'].update(org=identifier(link.get('org')), repo=repository)
            if production_team is not None:
                production_project(row, item, production_team)
        else:
            name = row.get('name')
            require(isinstance(name, str) and len(name) <= 253
                    and re.fullmatch(r'[A-Za-z0-9.-]+', name))
            item = {'name': name}
            for field in ('gitBranch', 'customEnvironmentId'):
                value = row.get(field)
                require(value is None or isinstance(value, str) and len(value) <= 256
                        and not any(ord(c) < 32 for c in value))
                if field in row:
                    item[field] = value
            require(row.get('verified') is None or type(row['verified']) is bool)
            if 'verified' in row:
                item['verified'] = row['verified']
        output.append(item)
    pagination = body.get('pagination')
    require(isinstance(pagination, dict) and 'next' in pagination)
    cursor = pagination['next']
    require(cursor is None or type(cursor) in (int, str) and re.fullmatch(r'[0-9]{1,20}', str(cursor)))
    return {key: output, 'pagination': {'next': cursor}}


def selected(arguments):
    if arguments == ['teams', 'ls', '--format', 'json']:
        return '/v2/teams', 'teams', {'limit': '100'}, None, True
    require(3 <= len(arguments) <= 7 and arguments[0] == 'api')
    endpoint = urllib.parse.urlsplit(arguments[1])
    require(not endpoint.scheme and not endpoint.netloc and not endpoint.fragment
            and '%' not in endpoint.path and '\\' not in endpoint.path)
    path = endpoint.path
    if path == '/v2/user':
        key = 'user'
    elif path == '/v2/teams':
        key = 'teams'
    elif path == '/v9/projects':
        key = 'projects'
    else:
        require(re.fullmatch(r'/v9/projects/[A-Za-z0-9_-]{1,128}/domains', path))
        key = 'domains'
    query = urllib.parse.parse_qsl(endpoint.query, keep_blank_values=True, strict_parsing=True)
    require(len(query) == len(dict(query)) and len(endpoint.query) <= 256)
    query = dict(query)
    allowed = {'limit', 'from' if key == 'projects' else 'until'} if key != 'user' else set()
    if key == 'domains':
        allowed.add('production')
    require(set(query) <= allowed)
    for name, value in query.items():
        if name == 'production':
            require(value == 'true')
        elif name == 'limit':
            require(re.fullmatch(r'[0-9]{1,3}', value) and 1 <= int(value) <= 100)
        else:
            require(re.fullmatch(r'[0-9]{1,20}', value))
    flags, team, paginate, raw = arguments[2:], None, False, False
    while flags:
        flag, flags = flags[0], flags[1:]
        if flag == '--raw':
            require(not raw)
            raw = True
        elif flag == '--paginate':
            require(not paginate)
            paginate = True
        elif flag == '--scope':
            require(team is None and flags)
            team, flags = identifier(flags[0]), flags[1:]
        else:
            require(False)
    require(raw and (key not in ('projects', 'domains') or team is not None))
    require(key != 'user' or team is None and not paginate)
    if key != 'user':
        query.setdefault('limit', '100')
    return path, key, query, team, paginate


def execute(arguments, fetch=request, expected_user=None):
    if arguments[:1] == ['production-deployment']:
        require(len(arguments) == 3 and arguments[1] == '--project')
        return read_production_deployment(arguments[2], fetch, expected_user)
    production = arguments.count('--production-metadata') == 1
    if production:
        require(arguments[-1] == '--production-metadata')
        arguments = arguments[:-1]
    path, key, query, team, paginate = selected(arguments)
    require(not production or key == 'projects')
    if expected_user is not None:
        identifier(expected_user)
        identity = fetch('/v2/user', {}).get('user')
        require(isinstance(identity, dict) and identity.get('id') == expected_user)
        if key == 'user':
            return {'user': {'id': expected_user, 'username': identifier(identity.get('username'))}}
    if team:
        resolved = fetch('/teams/' + team, {})
        require(resolved.get('slug') == team)
        query['teamId'] = identifier(resolved.get('id'))
    if key == 'user':
        row = fetch(path, query).get('user')
        require(isinstance(row, dict))
        return {'user': {'id': identifier(row.get('id')), 'username': identifier(row.get('username'))}}
    all_rows, seen = [], set()
    for _ in range(32):
        body = filtered(fetch(path, query), key, query['teamId'] if production else None)
        all_rows += body[key]
        require(len(all_rows) <= (16 if key == 'teams' else 4096))
        cursor = body['pagination']['next']
        if not paginate:
            return body
        if cursor is None:
            return {key: all_rows, 'pagination': {'next': None}}
        require(str(cursor) not in seen)
        seen.add(str(cursor))
        query['from' if key == 'projects' else 'until'] = str(cursor)
    require(False)


def main():
    try:
        expected = identifier(os.environ.get('VERCEL_EXPECTED_USER_ID', ''))
        result = execute(sys.argv[1:], expected_user=expected)
        print(json.dumps(result))
        return 0
    except Exception:
        print('Vercel inventory failed; check the selected access route. Private details withheld.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

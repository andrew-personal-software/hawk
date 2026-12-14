import { HAWK, loadApp, parseSpec, slotPort, VERSION } from './config.ts'
import { ensureDb } from './db.ts'
import { out, readState, writeUnits } from './release.ts'
import type { App, Sys } from './types.ts'

export const specPath = (app: string) => `/etc/hawk/apps/${app}.json`
export const IMAGES = '/var/lib/hawk-images'

/** Root. User, dirs, DB role, units, runner sudo rule and Caddy site for a podman app. Safe to re-run. */
export async function setup(name: string, checkout: string | undefined, sys: Sys, domain: string): Promise<void> {
  const from = checkout ? `${checkout}/deploy/hawk.json` : specPath(name)
  const text = sys.read(from)
  if (text === null) throw new Error(`no ${from}. Pass a checkout of ${name}: sudo hawk setup ${name} <checkout>`)
  const spec = parseSpec(JSON.parse(text), name)

  out.log(`==> user and dirs: ${name}`)
  try {
    await sys.run('id', ['-u', name])
  } catch {
    await sys.run('useradd', ['--system', '--user-group', '--home-dir', `/var/lib/${name}`, '--no-create-home', '--shell', '/usr/sbin/nologin', name])
  }
  await sys.run('install', ['-d', '-o', name, '-g', name, '-m', '0750', `/var/lib/${name}`, `/var/backups/${name}`])
  sys.write(specPath(name), JSON.stringify(spec), 0o644)

  out.log(`==> postgres: role and schema ${name}`)
  await ensureDb(name, sys)

  const app = await loadApp(name, sys)
  // Same lock as release: a deploy mid-cutover would otherwise get its slot switched back.
  const unlock = sys.lock(`hawk-${name}`)
  try {
    await liveSetup(app, sys)
  } finally {
    unlock()
  }
  out.log(`Done. ${name} is at https://${name}.${domain}. The first deploy starts it.`)
}

async function liveSetup(app: App, sys: Sys): Promise<void> {
  const name = app.name, spec = app.spec
  const live = readState(name, sys)?.slot ?? 'blue'
  out.log(`==> units (live slot: ${live})`)
  await writeUnits(app, live, sys)
  await sys.run('systemctl', ['daemon-reload'])
  for (const job of Object.keys(spec.jobs ?? {})) await sys.run('systemctl', ['enable', '--now', `${name}-${job}.timer`])

  out.log('==> sudoers: hawk-runner may run hawk release')
  const sudoers = `/etc/sudoers.d/hawk-${name}`
  const rule = `hawk-runner ALL=(root) NOPASSWD: /usr/local/bin/hawk release ${name} *\n`
  if (sys.read(sudoers) !== rule) {
    sys.write(`${sudoers}.tmp`, rule, 0o440)
    try {
      await sys.run('visudo', ['-cqf', `${sudoers}.tmp`])
    } catch (e) {
      sys.remove(`${sudoers}.tmp`)
      throw e
    }
    await sys.run('mv', [`${sudoers}.tmp`, sudoers])
  }

  const site = [name, `127.0.0.1:${slotPort(app, live)}`]
  // setup.sh reads AUTH and AUTH_OPEN from its environment.
  if (app.auth) await sys.run('env', ['AUTH=authentik', `AUTH_OPEN=${app.auth.open}`, `${HAWK}/caddy/setup.sh`, ...site])
  else await sys.run(`${HAWK}/caddy/setup.sh`, site)
}

/** Runner, from the tag checkout. Builds the image and hands it to root through /var/lib/hawk-images. */
export async function build(name: string, checkout: string, version: string, sys: Sys): Promise<void> {
  if (!VERSION.test(version)) throw new Error('version must look like 1.2.3')
  const text = sys.read(`${checkout}/deploy/hawk.json`)
  if (text === null) throw new Error(`no deploy/hawk.json in ${checkout}`)
  const spec = parseSpec(JSON.parse(text), name)
  const tag = `localhost/${name}:${version}`
  out.log(`==> build ${tag}`)
  try {
    await sys.run('podman', ['build', '--build-arg', `VERSION=${version}`, '-f', `${checkout}/Containerfile`, '-t', tag, checkout])
    // One deploy per app at a time, so any older tar of this app is from a release that failed.
    const ours = new RegExp(`^${name}-\\d+\\.\\d+\\.\\d+\\.(tar|json)$`)
    for (const f of sys.list(IMAGES)) if (ours.test(f)) sys.remove(`${IMAGES}/${f}`)
    await sys.run('podman', ['save', '-o', `${IMAGES}/${name}-${version}.tar`, tag])
    sys.write(`${IMAGES}/${name}-${version}.json`, JSON.stringify(spec), 0o640)
    await sys.run('podman', ['rmi', tag])
  } finally {
    // Keeps a week of layer cache so builds stay fast.
    await sys.run('podman', ['system', 'prune', '-f', '--filter', 'until=168h']).catch((e: Error) => out.log(`warning: prune: ${e.message}`))
  }
}

/** The same site file caddy/setup.sh writes, pointed at one slot. */
export const renderSite = (app: string, domain: string, port: number): string =>
  `${app}.${domain} {\n\timport tailnet\n\treverse_proxy 127.0.0.1:${port}\n}`

const UPSTREAM = /^(\s*reverse_proxy) 127\.0\.0\.1:\d+$/m

/** Points a site file caddy/setup.sh wrote at another slot. Keeps the rest, such as the Authentik block. */
export function repointSite(text: string, port: number): string {
  if (!UPSTREAM.test(text)) throw new Error('no "reverse_proxy 127.0.0.1:<port>" line in the site file')
  return text.replace(UPSTREAM, `$1 127.0.0.1:${port}`)
}

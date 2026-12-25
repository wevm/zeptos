/**
 * Subscription logins on the client: `client.login` signs in to a Claude or ChatGPT subscription
 * and reads, refreshes, or deletes the login `zeptos login` shares.
 * @module
 */
import * as Login from '../login/Login.js'
import * as Plugin from '../Plugin.js'

/**
 * Returns a plugin that adds `client.login`, a {@link Login.Login} for `issuer`'s subscription,
 * saved where `zeptos login` saves it. Pass the plugin's `plan` as the provider's `plan`, so requests
 * send the login's token, refreshed past its deadline. Needs Node.
 *
 * @example
 * ```ts
 * import { Client } from 'zeptos'
 * import { login } from 'zeptos/plugins'
 * import { anthropic } from 'zeptos/providers'
 *
 * const claude = login({ issuer: 'claude' })
 * const client = Client.create({
 *   plugins: [claude],
 *   providers: [anthropic({ plan: claude.plan })],
 * })
 * if (!(await client.login.read()))
 *   await client.login.signIn({ open: (url) => console.log(url) })
 * ```
 */
export function login<const issuer extends Login.Issuer>(
  options: login.Options<issuer>,
): login.ReturnType<issuer> {
  const instance = Login.create(options)
  return { ...Plugin.from({ clientActions: () => instance, id: 'login' }), plan: instance.plan }
}

/** Types of {@link login}. */
export declare namespace login {
  type Options<issuer extends Login.Issuer = Login.Issuer> = Login.create.Options<issuer>

  type ReturnType<issuer extends Login.Issuer = Login.Issuer> = Plugin.Plugin<
    'login',
    unknown,
    Login.Login<issuer>
  > & {
    /** The login's credentials for one request, for the provider's `plan`. */
    plan: Login.Login<issuer>['plan']
  }
}

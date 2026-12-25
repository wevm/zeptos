/**
 * A certificate for `localhost` that signs itself, for a test's TLS server.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Path from 'node:path'

/** Writes a certificate and its key into `dir`. */
export async function create(dir: string): Promise<create.ReturnType> {
  const file = Path.join(dir, 'cert.pem')
  const key = Path.join(dir, 'key.pem')
  const args = 'req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost'.split(' ')
  ChildProcess.execFileSync(
    'openssl',
    [...args, '-addext', 'subjectAltName=DNS:localhost', '-keyout', key, '-out', file],
    { stdio: 'ignore' },
  )
  return {
    file,
    pem: { cert: await Fs.readFile(file, 'utf8'), key: await Fs.readFile(key, 'utf8') },
  }
}

/** Types of {@link create}. */
export declare namespace create {
  type ReturnType = {
    /** The path of the certificate. */
    file: string
    /** The certificate and its key, in PEM. */
    pem: { cert: string; key: string }
  }
}

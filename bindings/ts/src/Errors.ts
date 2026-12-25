/**
 * The base error every zeptos error extends.
 * @module
 */

/**
 * Base error class inherited by all errors thrown by zeptos.
 *
 * @example
 * ```ts
 * import { Errors } from 'zeptos'
 *
 * throw new Errors.BaseError('The session is closed.')
 * ```
 */
export class BaseError<cause extends Error | undefined = undefined> extends Error {
  /** The underlying detail, such as the engine's own message. */
  details: string
  /** The message without details. */
  shortMessage: string

  override cause: cause
  override name = 'BaseError'

  constructor(shortMessage: string, options: BaseError.Options<cause> = {}) {
    const details = options.details ?? options.cause?.message ?? ''
    const message = [shortMessage, ...(details ? ['', `Details: ${details}`] : [])].join('\n')

    super(message, options.cause ? { cause: options.cause } : undefined)

    this.cause = options.cause as cause
    this.details = details
    this.shortMessage = shortMessage
  }
}

/** Types of {@link BaseError}. */
export declare namespace BaseError {
  type Options<cause extends Error | undefined = Error | undefined> = {
    /** The error that caused this one. */
    cause?: cause | undefined
    /** The underlying detail. Defaults to the cause's message. */
    details?: string | undefined
  }
}

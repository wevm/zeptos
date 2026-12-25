/**
 * Runs after each test in every suite: closes the test's replay servers and fails the test when
 * one refused a request.
 * @module
 */
import * as Replay from './Replay.js'

afterEach(() => Replay.verify())

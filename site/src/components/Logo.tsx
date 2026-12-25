/**
 * The zeptos mark: a square with a smaller solid square in its corner, a zoom by orders of
 * magnitude toward 10⁻²¹. It draws on a 16-unit grid, so every edge lands on a whole pixel at 16
 * and 32 px, and scales up unchanged.
 * @module
 */

const path = 'M0 0h16v16H0z M2 2v12h7V9h5V2z'

/** The mark at `size` px. */
export function Mark(props: { size?: number }) {
  const size = props.size ?? 16
  return (
    <svg
      aria-hidden
      fill="currentColor"
      height={size}
      shapeRendering="crispEdges"
      viewBox="0 0 16 16"
      width={size}
    >
      <path d={path} fillRule="evenodd" />
    </svg>
  )
}

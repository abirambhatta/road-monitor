/**
 * Puts places that are closer together than `gap` (degrees of longitude) into one group, so their pins do not cover
 * each other. The first place of the list that is not in a group yet starts the next one, and keeps its position.
 */
export function groupPins<T extends { lat: number; lon: number }>(places: T[], gap: number): T[][] {
  const groups: T[][] = [];
  for (const p of places) {
    const k = Math.cos((p.lat * Math.PI) / 180); // a degree of latitude is longer on the map
    const near = groups.find((g) => Math.hypot(g[0].lon - p.lon, (g[0].lat - p.lat) / k) < gap);
    if (near) near.push(p);
    else groups.push([p]);
  }
  return groups;
}

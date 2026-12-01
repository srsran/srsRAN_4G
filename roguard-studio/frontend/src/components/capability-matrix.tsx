"use client";
import { useEffect, useState } from "react";
import { api } from "@/lib/studio";

export function CapabilityMatrix() {
  const [report, setReport] = useState<{
    features: { name: string; class: string; studio: string }[];
    executable_limits: Record<string, number>;
  }>();
  const [error, setError] = useState("");
  useEffect(() => {
    void api<typeof report>("/capabilities")
      .then(setReport)
      .catch((e) => setError(String(e)));
  }, []);
  return (
    <>
      {error && <p role="alert">{error}</p>}
      <table>
        <thead>
          <tr>
            <th>Capability</th>
            <th>Class</th>
            <th>Studio status</th>
          </tr>
        </thead>
        <tbody>
          {report?.features.map((f) => (
            <tr key={f.name}>
              <td>{f.name}</td>
              <td>{f.class}</td>
              <td>{f.studio}</td>
            </tr>
          ))}
        </tbody>
      </table>
      <p className="help-text">
        A — Native and integrated · B — Native, integration pending · C —
        Requires I/Q or channel processing · D — Unavailable through the current
        engine adapter · E — Visualization only.
      </p>
    </>
  );
}

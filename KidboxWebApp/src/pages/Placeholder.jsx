import { pick } from "../i18n/catalog";
import { useTranslation } from "../i18n/LocaleContext";

export default function Placeholder({ section }) {
  const { t, locale } = useTranslation();
  return (
    <div>
      <h1>{pick(section, locale)}</h1>
      <p style={{ color: "var(--muted)" }}>{t.shell.comingSoon}</p>
    </div>
  );
}

import { createContext, useContext, useEffect, useMemo, useState } from "react";
import { translations } from "./translations";
import { LOCALE_STORAGE_KEY, currentLocale } from "./current";

const LocaleContext = createContext(null);

export function LocaleProvider({ children }) {
  const [locale, setLocaleState] = useState(currentLocale);

  // `lang` sul documento: senza, il browser continua a trattare la pagina come
  // italiana per sillabazione, correttore e lettori di schermo.
  useEffect(() => {
    document.documentElement.lang = locale;
  }, [locale]);

  const value = useMemo(
    () => ({
      locale,
      t: translations[locale],
      setLocale: (next) => {
        if (!translations[next]) return;
        localStorage.setItem(LOCALE_STORAGE_KEY, next);
        setLocaleState(next);
      },
    }),
    [locale]
  );

  return <LocaleContext.Provider value={value}>{children}</LocaleContext.Provider>;
}

export function useTranslation() {
  const ctx = useContext(LocaleContext);
  if (!ctx) throw new Error("useTranslation must be used within LocaleProvider");
  return ctx;
}

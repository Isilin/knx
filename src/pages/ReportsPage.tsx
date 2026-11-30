import type { ReactNode } from "react";
import { ConsortiumManager } from "../components/ConsortiumManager.tsx";
import { HiddenCompanies } from "../components/HiddenCompanies.tsx";
import { MarketEventManager } from "../components/MarketEventManager.tsx";
import { RatingReviewList } from "../components/RatingReviewList.tsx";
import { useData } from "../data/DataProvider.tsx";
import { ApiKeysPanel } from "./reports/ApiKeysPanel.tsx";
import { Journal } from "./reports/Journal.tsx";
import { PendingReview } from "./reports/PendingReview.tsx";
import { usePending } from "./reports/usePending.ts";
import "./ReportsPage.css";

/**
 * Sign-in, shared by the protected pages: through dc-auth, the account shared by the Dreadcast
 * tools (the character's id and a password). It comes back to this page once signed in.
 */
export function SignIn({
  title = "Accès opérateur",
  children = <p>La validation des relevés est réservée aux opérateurs de KNX.</p>,
}: {
  title?: string;
  children?: ReactNode;
}) {
  const { source } = useData();
  return (
    <div className="signin">
      <h2>{title}</h2>
      {children}
      <p className="signin__hint">
        Connexion avec le compte des outils Dreadcast : l'identifiant de votre personnage et votre
        mot de passe.
      </p>
      <button className="button" type="button" onClick={() => source.signIn()}>
        Se connecter
      </button>
    </div>
  );
}

/** Who is signed in, and the way out: the head of the protected pages. */
export function SignedIn() {
  const { session, source } = useData();
  if (session?.state !== "signed-in") return null;
  return (
    <p className="reports__who">
      Connecté : {session.name} ({session.dreadcastId}){" "}
      <button type="button" className="linklike" onClick={() => void source.signOut()}>
        se déconnecter
      </button>
    </p>
  );
}

export function ReportsPage() {
  const { state, session } = useData();
  const dataset = state.status === "ready" ? state.dataset : null;
  const isAdmin = session?.state === "signed-in" && session.isAdmin;
  const { pending, error: pendingError, refresh } = usePending(isAdmin);

  return (
    <div className="reports">
      <header className="page-head">
        <div>
          <h1>Relevés</h1>
          <p>
            Chaque jour, le module du jeu envoie le rapport « Corporations » à KNX. L'envoi attend
            ici qu'un opérateur le contrôle et le publie ; le journal garde la trace des relevés
            publiés.
          </p>
        </div>
        <SignedIn />
      </header>

      {session === null ? (
        <p className="state" role="status">
          Vérification de l'accès…
        </p>
      ) : session.state === "anonymous" ? (
        <SignIn />
      ) : !session.isAdmin ? (
        <p className="note note--warn">
          <strong>Accès en lecture seule.</strong> Ce compte n'est pas opérateur de KNX.
        </p>
      ) : (
        <div className="reports__grid">
          <div className="reports__main">
            <PendingReview
              pending={pending}
              error={pendingError}
              dataset={dataset}
              onChanged={refresh}
            />
            {dataset ? <Journal dataset={dataset} /> : null}
          </div>
          <div className="reports__side">
            {state.status === "ready" ? <RatingReviewList market={state.market} /> : null}
            {state.status === "ready" ? <ConsortiumManager market={state.market} /> : null}
            {state.status === "ready" ? (
              <HiddenCompanies registry={state.dataset} market={state.market} />
            ) : null}
            {state.status === "ready" ? <MarketEventManager market={state.market} /> : null}
            <ApiKeysPanel />
          </div>
        </div>
      )}
    </div>
  );
}

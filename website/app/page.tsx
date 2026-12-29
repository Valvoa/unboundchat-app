// SPDX-License-Identifier: MIT
import Connect from '@/components/Connect';
import PocketAgent from '@/components/PocketAgent';
import GetStarted from '@/components/GetStarted';
import NoAccount from '@/components/NoAccount';
import OwnKey from '@/components/OwnKey';
import Closing from '@/components/Closing';
import Download from '@/components/Download';
import Faq from '@/components/Faq';
import Footer from '@/components/Footer';
import Header from '@/components/Header';
import Hero from '@/components/Hero';
import Languages from '@/components/Languages';
import ModelRibbon from '@/components/ModelRibbon';
import Plans from '@/components/Plans';
import Privacy from '@/components/Privacy';

export default function Home() {
  return (
    <>
      <a href="#main" className="skip-link">
        Skip to content
      </a>
      <Header />
      <main id="main" className="min-h-screen">
        <Hero />
        <ModelRibbon />
        <Connect />
        <PocketAgent />
        <GetStarted />
        <NoAccount />
        <Privacy />
        <OwnKey />
        <Languages />
        <Plans />
        <Download />
        <Faq />
        <Closing />
      </main>
      <Footer />
    </>
  );
}

// SPDX-License-Identifier: MIT
declare module "*.ts?raw" { const source:string;export default source; }

interface ImportMeta { glob(pattern:string,options:Record<string,unknown>):Record<string,unknown>; }

declare module "*.jsonc?raw" { const source: string; export default source; }

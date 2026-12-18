import {jsoup} from '../../third_party/drpy_parser/htmlParser.js';
const parser = new jsoup();
for (const name of ['pdfh', 'pdfa', 'pd', 'pdfl']) {
  globalThis[name] = parser[name].bind(parser);
}

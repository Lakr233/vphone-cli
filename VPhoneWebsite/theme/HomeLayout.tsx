import { useFrontmatter, useLocaleSiteData } from '@rspress/core/runtime';
import { HomeFooter, Link, HomeLayout as MarkdownHome } from '@rspress/core/theme-original';
import screenshot from '../../Documents/demo.jpeg';
import './home.css';

// A title, the contents of the manual and the related projects. The contents
// are the sidebar's; the texts are in the frontmatter of theme/home/<lang>.md.

type Marks = { yes: string; no: string; partly: string };
type Home = {
  hero: { name: string; text: string; tagline: string };
  screenshot: string;
  related: {
    title: string;
    items: { name: string; details: string; link: string }[];
    marks: Marks;
    columns: string[];
    rows: string[][];
  };
};
type Group = { text: string; items: { text: string; link: string }[] };

const symbols: Marks = { yes: '✓', no: '–', partly: '○' };

function Cell({ value, marks }: { value: string; marks: Marks }) {
  if (!(value in symbols)) {
    return <>{value}</>;
  }
  const mark = value as keyof Marks;
  return (
    <span role="img" aria-label={marks[mark]} className={`vp-mark vp-mark--${mark}`}>
      {symbols[mark]}
    </span>
  );
}

export function HomeLayout() {
  const { frontmatter } = useFrontmatter();
  const { sidebar } = useLocaleSiteData();
  if (import.meta.env.SSG_MD) {
    return <MarkdownHome />;
  }
  const { hero, screenshot: alt, related } = frontmatter as unknown as Home;
  const groups = Object.entries(sidebar ?? {}).find(([route]) => !route.includes('research'))?.[1] as unknown as Group[];
  return (
    <main className="vp-home">
      <h1>{hero.name}</h1>
      <p>{hero.text}</p>
      <p className="vp-quiet">{hero.tagline}</p>
      <img src={screenshot} alt={alt} width="1210" height="1130" />

      <nav className="vp-contents">
        {groups.map((group) => (
          <section key={group.text}>
            <h2>{group.text}</h2>
            <ul>
              {group.items.map((page) => (
                <li key={page.link}>
                  <Link href={page.link}>{page.text}</Link>
                </li>
              ))}
            </ul>
          </section>
        ))}
      </nav>

      <section className="vp-related">
        <h2>{related.title}</h2>
        <ul>
          {related.items.map((item) => (
            <li key={item.name}>
              <Link href={item.link}>{item.name}</Link>
              <span>{item.details}</span>
            </li>
          ))}
        </ul>
        <table>
          <thead>
            <tr>
              <td />
              {related.columns.map((column) => (
                <th key={column} scope="col">
                  {column}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {related.rows.map(([name, ...values]) => (
              <tr key={name}>
                <th scope="row">{name}</th>
                {values.map((value, index) => (
                  <td key={related.columns[index]}>
                    <Cell value={value} marks={related.marks} />
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
        <p className="vp-quiet vp-legend">
          {symbols.partly} {related.marks.partly}
        </p>
      </section>
      <HomeFooter />
    </main>
  );
}

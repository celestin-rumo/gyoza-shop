package ch.celestin.gyoza.product;

import ch.celestin.gyoza.support.AbstractIntegrationTest;
import org.junit.jupiter.api.Test;

import static org.hamcrest.Matchers.hasItems;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

class ProductControllerIT extends AbstractIntegrationTest {

    @Test
    void getProducts_isPubliclyAccessible_andReturnsTheSeededCatalog() throws Exception {
        mockMvc.perform(get("/api/products"))
                .andExpect(status().isOk())
                // The integration tests share one database: another class may already have
                // created a product, so only the seeded ones are asserted, not an exact list.
                .andExpect(jsonPath("$[*].name", hasItems("Chicken", "Vegetable")));
    }
}
